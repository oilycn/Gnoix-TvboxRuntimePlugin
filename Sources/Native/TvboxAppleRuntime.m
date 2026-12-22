//
//  TvboxAppleRuntime.m
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  基于 jo32/tvbox-silicon (beefb974eec94ee35a9d022a816b9bad8edf4d15) 的
//  Runtime/AppleRuntime/Native/AppleRuntime.m 适配，用于与 Gnoix 宿主安全共存。
//
//  与上游相比的关键适配：
//  1. 严禁调用 atexit(nativeExitHook)：Gnoix 宿主在 OTA 更新或容器切换时会主动 exit(0)。
//  2. 严禁调用 freopen(..., stderr) 劫持全局 stderr：改为独立追加写入 Caches/tvbox-runtime.log。
//  3. 堆上限下调为可用内存的 1/4（默认夹在 192 MB ~ 512 MB），并按 64 MB 步长探测连续地址空间。
//  4. 暴露运行态查询函数供 Swift 层状态页与 /health 接口读取。
//

#import <Foundation/Foundation.h>
#import "TvboxAppleRuntime.h"

#include <fcntl.h>
#include <limits.h>
#include <os/proc.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <TargetConditionals.h>

#if defined(TVBOX_RUNTIME_STUB_NATIVE) && TVBOX_RUNTIME_STUB_NATIVE
// 仅用于离线 --syntax-check：无 libTVAppleRuntime.a 时提供最小 JNI 类型声明，严禁用于正式产物。
#warning "TVBOX_RUNTIME_STUB_NATIVE=1：当前为仅语法检查桩模式，不可用于真机运行。"
typedef int jint;
typedef int jsize;
typedef unsigned short jchar;
typedef void *jclass;
typedef void *jmethodID;
typedef void *jstring;
typedef void *jobject;
#define JNI_OK 0
#define JNI_FALSE 0
#define JNI_VERSION_1_8 0x00010008
typedef struct JavaVMOption {
    char *optionString;
    void *extraInfo;
} JavaVMOption;
typedef struct JavaVMInitArgs {
    jint version;
    jint nOptions;
    JavaVMOption *options;
    unsigned char ignoreUnrecognized;
} JavaVMInitArgs;
typedef struct JNIEnv_ JNIEnv;
typedef struct JavaVM_ JavaVM;
static jint stub_CreateJavaVM(JavaVM **pvm, void **penv, void *args) {
    (void)pvm; (void)penv; (void)args;
    return -1;
}
#else
#include <jni.h>
#endif

static pthread_mutex_t startLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t stateLock = PTHREAD_MUTEX_INITIALIZER;
#if !defined(TVBOX_RUNTIME_STUB_NATIVE) || !TVBOX_RUNTIME_STUB_NATIVE
static JavaVM *runtimeVM = NULL;
static jclass bootstrap = NULL;
static jmethodID requestMethod = NULL;
#endif
static BOOL runtimeStarted = NO;
static BOOL failed = NO;
static BOOL cdsActive = NO;
static unsigned long long activeHeapLimitMB = 0;
static NSString *lastErrorMessage = @"";
static NSString *customStorageRoot = nil;
static NSString *customCacheDir = nil;

static NSString *effectiveCacheDirectory(void) {
    pthread_mutex_lock(&stateLock);
    NSString *overrideDir = customCacheDir;
    pthread_mutex_unlock(&stateLock);
    if (overrideDir.length > 0) {
        return overrideDir;
    }
    NSString *cache = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!cache || cache.length == 0) {
        cache = NSTemporaryDirectory();
    }
    return cache;
}

#if !defined(TVBOX_RUNTIME_STUB_NATIVE) || !TVBOX_RUNTIME_STUB_NATIVE
static NSString *effectiveStorageRoot(void) {
    pthread_mutex_lock(&stateLock);
    NSString *overrideRoot = customStorageRoot;
    pthread_mutex_unlock(&stateLock);
    if (overrideRoot.length > 0) {
        return overrideRoot;
    }
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    if (!appSupport || appSupport.length == 0) {
        appSupport = effectiveCacheDirectory();
    }
    return [appSupport stringByAppendingPathComponent:@"GnoixTvboxRuntime"];
}

static NSString *runtimeVersionString(const char *resourcePath) {
    if (!resourcePath || resourcePath[0] == '\0') return @"unknown";
    NSString *path = [@(resourcePath) stringByAppendingPathComponent:@"runtime-version"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length > 0 ? trimmed : @"unknown";
}

static NSString *cdsArchivePathForRuntime(const char *resourcePath, unsigned long long heapMB) {
    NSString *cdsDir = [effectiveStorageRoot() stringByAppendingPathComponent:@"cds"];
    [[NSFileManager defaultManager] createDirectoryAtPath:cdsDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *ver = runtimeVersionString(resourcePath);
    return [cdsDir stringByAppendingPathComponent:[NSString stringWithFormat:@"zero-%@-%llum.jsa", ver, heapMB]];
}
#endif

static NSString *runtimeLogFilePath(void) {
    return [effectiveCacheDirectory() stringByAppendingPathComponent:@"tvbox-runtime.log"];
}

static NSString *javaLogFilePath(void) {
    return [effectiveCacheDirectory() stringByAppendingPathComponent:@"tvbox-java.log"];
}

static void trimLogFileInPlace(NSString *logPath, NSUInteger maxBytes, NSUInteger keepBytes, NSString *previousName) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:logPath error:NULL];
    if ([attrs fileSize] > maxBytes) {
        NSData *existing = [NSData dataWithContentsOfFile:logPath];
        if (existing.length > keepBytes) {
            NSData *tail = [existing subdataWithRange:NSMakeRange(existing.length - keepBytes, keepBytes)];
            const char *bytes = tail.bytes;
            const char *nl = memchr(bytes, '\n', tail.length);
            if (nl && (NSUInteger)(nl - bytes + 1) < tail.length) {
                tail = [tail subdataWithRange:NSMakeRange((NSUInteger)(nl - bytes + 1), tail.length - (NSUInteger)(nl - bytes + 1))];
            }
            [tail writeToFile:logPath atomically:YES];
        }
    }
    if (previousName.length > 0) {
        NSString *previous = [[logPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:previousName];
        if ([fm fileExistsAtPath:previous]) {
            [fm removeItemAtPath:previous error:NULL];
        }
    }
}

static void runtimeLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void runtimeLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSLog(@"[TvboxRuntime] %@", message);

    static pthread_mutex_t logLock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&logLock);
    @autoreleasepool {
        NSString *logPath = runtimeLogFilePath();
        NSFileManager *fm = [NSFileManager defaultManager];
        trimLogFileInPlace(logPath, 512 * 1024, 256 * 1024, @"tvbox-runtime.previous.log");
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], message];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (data) {
            if (![fm fileExistsAtPath:logPath]) {
                [data writeToFile:logPath atomically:YES];
            } else {
                NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:logPath];
                if (handle) {
                    @try {
                        [handle seekToEndOfFile];
                        [handle writeData:data];
                    } @catch (NSException *ignored) {
                    }
                    [handle closeFile];
                }
            }
        }
    }
    pthread_mutex_unlock(&logLock);
}

static void setLastError(NSString *message) {
    pthread_mutex_lock(&stateLock);
    lastErrorMessage = message ? [message copy] : @"";
    pthread_mutex_unlock(&stateLock);
}

static char *errorResponse(NSDictionary *envelope) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:envelope options:0 error:NULL];
    if (!data) {
        return strdup("{\"error\":\"无法序列化错误响应\"}");
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    const char *utf8 = text.UTF8String;
    return utf8 ? strdup(utf8) : strdup("{\"error\":\"错误响应 UTF-8 转换失败\"}");
}

static char *failure(const char *message) {
    NSString *nsMsg = message ? @(message) : @"未知错误";
    setLastError(nsMsg);
    return errorResponse(@{@"error": nsMsg});
}

static char *requestFailure(const char *message) {
    NSString *nsMsg = message ? @(message) : @"请求执行失败";
    setLastError(nsMsg);
    return errorResponse(@{@"error": nsMsg, @"errorCode": @"embedded_request"});
}

static unsigned long long heapLimit(void) {
    unsigned long long available = 0;
#if (TARGET_OS_IOS || TARGET_OS_TV) && !TARGET_OS_SIMULATOR
    if (@available(iOS 13.0, tvOS 13.0, *)) {
        available = os_proc_available_memory();
    }
#endif
    if (available == 0) {
        available = NSProcessInfo.processInfo.physicalMemory / 4;
    }
    // 为 Gnoix 宿主、播放器、Unicorn 及其他插件留出充足原生内存：取可用内存的 1/4，夹在 192 MB ~ 512 MB。
    unsigned long long megabytes = available / 4 / (1024 * 1024);
    if (megabytes < 192) megabytes = 192;
    if (megabytes > 512) megabytes = 512;
    return megabytes;
}

static bool canReserveHeap(unsigned long long megabytes) {
    size_t heap = (size_t)megabytes << 20;
    size_t classes = (size_t)128 << 20;
    void *heapSpace = mmap(NULL, heap, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    if (heapSpace == MAP_FAILED) return false;
    void *classSpace = mmap(NULL, classes, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    munmap(heapSpace, heap);
    if (classSpace == MAP_FAILED) return false;
    munmap(classSpace, classes);
    return true;
}

static unsigned long long fittedHeap(unsigned long long megabytes) {
    for (; megabytes >= 64; megabytes -= 64) {
        if (canReserveHeap(megabytes)) return megabytes;
    }
    return 0;
}

static void abortHook(void) {
    runtimeLog(@"JVM 触发致命错误（abortHook）");
    abort();
}

static void exitHook(jint code) {
    // 仅拦截 Java 代码（例如爬虫源）私自调用的 System.exit，绝不使用全局 atexit() 拦截宿主退出。
    runtimeLog(@"Java 代码调用了 System.exit(%d)，已拦截并 abort 以便生成堆栈报告", (int)code);
    abort();
}

// OpenJDK Zero 的信号处理器会读取 ucontext pc，但 Zero 未实现 ucontext_get_pc，会导致任何异常变成 JVM 内部 abort。
// 恢复系统原有故障信号处理器，确保崩溃报告指向真实调用栈。
static const int faultSignals[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP};
enum { faultSignalCount = sizeof(faultSignals) / sizeof(faultSignals[0]) };
static void leaveFaultsToTheSystem(const struct sigaction *before) {
    for (int i = 0; i < faultSignalCount; i++) {
        struct sigaction now;
        if (sigaction(faultSignals[i], NULL, &now) != 0) continue;
        bool changed = (now.sa_flags & SA_SIGINFO) != (before[i].sa_flags & SA_SIGINFO)
            || ((now.sa_flags & SA_SIGINFO) ? now.sa_sigaction != before[i].sa_sigaction : now.sa_handler != before[i].sa_handler);
        if (changed && sigaction(faultSignals[i], &before[i], NULL) == 0) {
            runtimeLog(@"已将信号 %d 交还系统处理", faultSignals[i]);
        }
    }
}

static void watchMemoryPressure(const char *resourcePath) {
    static dispatch_source_t source = nil;
    if (source != nil) return;
    NSString *resources = @(resourcePath);
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    // 仅在严重内存告警时触发 trim 并增加 60 秒节流，避免视频播放期间轻度 WARN 频繁拆毁热态运行时。
    source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                                    DISPATCH_MEMORYPRESSURE_CRITICAL,
                                    queue);
    dispatch_source_set_event_handler(source, ^{
        static CFAbsoluteTime lastMemoryTrimAt = 0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (lastMemoryTrimAt > 0 && now - lastMemoryTrimAt < 60.0) {
            runtimeLog(@"收到严重内存告警，距上次 trim 不足 60 秒，本次跳过");
            return;
        }
        lastMemoryTrimAt = now;
        runtimeLog(@"收到系统严重内存告警，准备触发 JVM trim");
        TVAppleRuntimeTrimIfStarted(resources.UTF8String);
    });
    dispatch_resume(source);
}

#if !defined(TVBOX_RUNTIME_STUB_NATIVE) || !TVBOX_RUNTIME_STUB_NATIVE
// 替换孤立 UTF-16 代理项为 U+FFFD，防止 UTF8String 返回 nil 导致崩溃。
static NSString *stringFromJava(const jchar *characters, jsize length) {
    unichar *copy = malloc(((size_t)length + 1) * sizeof(unichar));
    if (!copy) return nil;
    for (jsize i = 0; i < length; i++) {
        unichar c = characters[i];
        if (CFStringIsSurrogateHighCharacter(c) && i + 1 < length && CFStringIsSurrogateLowCharacter(characters[i + 1])) {
            copy[i] = c;
            copy[i + 1] = characters[i + 1];
            i++;
        } else {
            copy[i] = (CFStringIsSurrogateHighCharacter(c) || CFStringIsSurrogateLowCharacter(c)) ? 0xFFFD : c;
        }
    }
    return [[NSString alloc] initWithCharactersNoCopy:copy length:(NSUInteger)length freeWhenDone:YES];
}

static char *performRequest(JNIEnv *env, const char *requestJSON) {
    NSString *requestText = requestJSON ? [[NSString alloc] initWithUTF8String:requestJSON] : nil;
    if (!requestText || requestText.length > INT_MAX) {
        return requestFailure("插件请求包含无效文本");
    }
    NSUInteger length = requestText.length;
    unichar *characters = malloc((length + 1) * sizeof(unichar));
    if (!characters) {
        return requestFailure("内存不足，无法构造 JVM 请求");
    }
    [requestText getCharacters:characters range:NSMakeRange(0, length)];
    jstring input = (*env)->NewString(env, (const jchar *)characters, (jsize)length);
    free(characters);
    if (!input) {
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
        }
        return requestFailure("无法创建 JVM 请求字符串");
    }
    jstring output = (jstring)(*env)->CallStaticObjectMethod(env, bootstrap, requestMethod, input);
    (*env)->DeleteLocalRef(env, input);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        if (output) (*env)->DeleteLocalRef(env, output);
        return requestFailure("内嵌 JVM 执行请求时抛出未捕获异常");
    }
    if (!output) {
        return requestFailure("JVM 运行时未返回响应");
    }
    jsize outputLength = (*env)->GetStringLength(env, output);
    const jchar *outputCharacters = (*env)->GetStringChars(env, output, NULL);
    char *result = NULL;
    if (outputCharacters) {
        NSString *text = stringFromJava(outputCharacters, outputLength);
        const char *utf8 = text.UTF8String;
        result = utf8 ? strdup(utf8) : requestFailure("JVM 响应转换 UTF-8 失败");
        (*env)->ReleaseStringChars(env, output, outputCharacters);
    } else {
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
        }
        result = requestFailure("无法读取 JVM 响应字符串");
    }
    (*env)->DeleteLocalRef(env, output);
    return result;
}

// 将 Java 内部 System.out / System.err 重定向到独立日志文件（不触碰全局 POSIX fd 2 / 宿主 stderr）。
static void redirectJavaStreamsToFile(JNIEnv *env) {
    NSString *logPath = javaLogFilePath();
    trimLogFileInPlace(logPath, 512 * 1024, 256 * 1024, @"tvbox-java.previous.log");

    jclass fosClass = (*env)->FindClass(env, "java/io/FileOutputStream");
    jclass psClass = (*env)->FindClass(env, "java/io/PrintStream");
    jclass sysClass = (*env)->FindClass(env, "java/lang/System");
    if (!fosClass || !psClass || !sysClass) {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        runtimeLog(@"重定向 Java 输出失败：找不到基础 IO/System 类");
        return;
    }

    jmethodID fosInit = (*env)->GetMethodID(env, fosClass, "<init>", "(Ljava/lang/String;Z)V");
    jmethodID psInit = (*env)->GetMethodID(env, psClass, "<init>", "(Ljava/io/OutputStream;ZLjava/lang/String;)V");
    jmethodID setOut = (*env)->GetStaticMethodID(env, sysClass, "setOut", "(Ljava/io/PrintStream;)V");
    jmethodID setErr = (*env)->GetStaticMethodID(env, sysClass, "setErr", "(Ljava/io/PrintStream;)V");
    jstring jPath = (*env)->NewStringUTF(env, logPath.UTF8String);
    jstring jCharset = (*env)->NewStringUTF(env, "UTF-8");

    if (fosInit && psInit && setOut && setErr && jPath && jCharset) {
        jobject fos = (*env)->NewObject(env, fosClass, fosInit, jPath, JNI_TRUE);
        if (fos && !(*env)->ExceptionCheck(env)) {
            jobject ps = (*env)->NewObject(env, psClass, psInit, fos, JNI_TRUE, jCharset);
            if (ps && !(*env)->ExceptionCheck(env)) {
                (*env)->CallStaticVoidMethod(env, sysClass, setOut, ps);
                (*env)->CallStaticVoidMethod(env, sysClass, setErr, ps);
                if ((*env)->ExceptionCheck(env)) {
                    (*env)->ExceptionClear(env);
                    runtimeLog(@"重定向 Java System.out/System.err 调用异常，已忽略");
                } else {
                    runtimeLog(@"已将 Java System.out/System.err 重定向至 %@", logPath);
                }
                (*env)->DeleteLocalRef(env, ps);
            }
            (*env)->DeleteLocalRef(env, fos);
        }
    }

    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        runtimeLog(@"重定向 Java 输出过程中出现 JNI 异常，已忽略");
    }
    if (jPath) (*env)->DeleteLocalRef(env, jPath);
    if (jCharset) (*env)->DeleteLocalRef(env, jCharset);
    (*env)->DeleteLocalRef(env, fosClass);
    (*env)->DeleteLocalRef(env, psClass);
    (*env)->DeleteLocalRef(env, sysClass);
}
#endif

bool TVAppleRuntimeIsStarted(void) {
    pthread_mutex_lock(&stateLock);
    bool value = runtimeStarted;
    pthread_mutex_unlock(&stateLock);
    return value;
}

bool TVAppleRuntimeHasFailed(void) {
    pthread_mutex_lock(&stateLock);
    bool value = failed;
    pthread_mutex_unlock(&stateLock);
    return value;
}

unsigned long long TVAppleRuntimeHeapLimitMB(void) {
    pthread_mutex_lock(&stateLock);
    unsigned long long value = activeHeapLimitMB;
    pthread_mutex_unlock(&stateLock);
    return value > 0 ? value : heapLimit();
}

char *TVAppleRuntimeCopyLastError(void) {
    pthread_mutex_lock(&stateLock);
    const char *utf8 = lastErrorMessage.UTF8String ?: "";
    char *copy = strdup(utf8);
    pthread_mutex_unlock(&stateLock);
    return copy;
}

char *TVAppleRuntimeCopyLogPath(void) {
    @autoreleasepool {
        const char *utf8 = runtimeLogFilePath().UTF8String ?: "";
        return strdup(utf8);
    }
}

char *TVAppleRuntimeCopyJavaLogPath(void) {
    @autoreleasepool {
        const char *utf8 = javaLogFilePath().UTF8String ?: "";
        return strdup(utf8);
    }
}

void TVAppleRuntimeAppendLog(const char *message) {
    if (!message || message[0] == '\0') return;
    @autoreleasepool {
        NSString *text = [NSString stringWithUTF8String:message];
        if (!text) text = [NSString stringWithCString:message encoding:NSISOLatin1StringEncoding];
        if (text.length > 0) {
            runtimeLog(@"%@", text);
        }
    }
}

bool TVAppleRuntimeIsCDSActive(void) {
    pthread_mutex_lock(&stateLock);
    bool value = cdsActive;
    pthread_mutex_unlock(&stateLock);
    return value;
}

void TVAppleRuntimeSetStoragePaths(const char *storageRoot, const char *cacheDir) {
    pthread_mutex_lock(&stateLock);
    customStorageRoot = (storageRoot && storageRoot[0] != '\0') ? [@(storageRoot) copy] : nil;
    customCacheDir = (cacheDir && cacheDir[0] != '\0') ? [@(cacheDir) copy] : nil;
    pthread_mutex_unlock(&stateLock);
}

const char *TVAppleRuntimeEngineMode(void) {
    return "on-device";
}

const char *TVAppleRuntimeVMName(void) {
    return "OpenJDK Zero (免 JIT)";
}

bool TVAppleRuntimeDumpCDS(const char *resourcePath, const char *archivePath) {
    @autoreleasepool {
#if defined(TVBOX_RUNTIME_STUB_NATIVE) && TVBOX_RUNTIME_STUB_NATIVE
        (void)resourcePath;
        (void)archivePath;
        return false;
#else
        if (!resourcePath || !archivePath || archivePath[0] == '\0') return false;
        NSString *root = @(resourcePath);
        NSString *targetPath = @(archivePath);
        NSString *tmpPath = [targetPath stringByAppendingString:@".tmp"];
        NSString *host = [root stringByAppendingPathComponent:@"JavaHost"];
        NSString *bindingsJar = [host stringByAppendingPathComponent:@"apple-bindings.jar"];
        NSString *hostJar = [host stringByAppendingPathComponent:@"host.jar"];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:bindingsJar] || ![fm fileExistsAtPath:hostJar]) {
            return false;
        }
        [fm createDirectoryAtPath:[targetPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:NULL];
        [fm removeItemAtPath:tmpPath error:NULL];

        unsigned long long megabytes = fittedHeap(heapLimit());
        if (megabytes == 0) return false;
        NSString *classpath = [NSString stringWithFormat:@"%@:%@", bindingsJar, hostJar];
        NSArray<NSString *> *libFiles = [[fm contentsOfDirectoryAtPath:[host stringByAppendingPathComponent:@"lib"] error:NULL]
                                         sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *file in libFiles) {
            if ([file.pathExtension isEqualToString:@"jar"]) {
                classpath = [classpath stringByAppendingFormat:@":%@/lib/%@", host, file];
            }
        }
        runtimeLog(@"📦 [CDS] 开始为 OpenJDK Zero 生成共享归档：%@ (-Xmx%llum)", targetPath.lastPathComponent, megabytes);
        NSArray<NSString *> *arguments = @[
            [NSString stringWithFormat:@"-Xmx%llum", megabytes],
            @"-Xms32m",
            @"-Xss2m",
            @"-Xshare:dump",
            [@"-XX:SharedArchiveFile=" stringByAppendingString:tmpPath],
            @"-XX:CompressedClassSpaceSize=128m",
            [NSString stringWithFormat:@"-XX:MaxMetaspaceSize=%um", megabytes >= 512 ? 320u : 256u],
            @"-XX:+UseSerialGC",
            @"-XX:+DisableAttachMechanism",
            @"-Xrs",
            [@"-Djava.home=" stringByAppendingString:[root stringByAppendingPathComponent:@"lib"]],
            [@"-Djava.class.path=" stringByAppendingString:classpath],
            [@"-Djava.io.tmpdir=" stringByAppendingString:NSTemporaryDirectory()]
        ];
        NSUInteger argCount = arguments.count;
        JavaVMOption *options = calloc(argCount, sizeof(JavaVMOption));
        if (!options) return false;
        for (NSUInteger i = 0; i < argCount; i++) {
            options[i].optionString = (char *)arguments[i].UTF8String;
            options[i].extraInfo = NULL;
        }
        JavaVMInitArgs init = {
            .version = JNI_VERSION_1_8,
            .nOptions = (jint)argCount,
            .options = options,
            .ignoreUnrecognized = JNI_TRUE
        };
        JavaVM *dumpVM = NULL;
        JNIEnv *dumpEnv = NULL;
        // 注意：OpenJDK -Xshare:dump 完成后会自动退出当前子进程，仅应在独立 LiveProcess Worker 中调用。
        jint status = JNI_CreateJavaVM(&dumpVM, (void **)&dumpEnv, &init);
        free(options);
        if (status == JNI_OK && [fm fileExistsAtPath:tmpPath]) {
            [fm removeItemAtPath:targetPath error:NULL];
            [fm moveItemAtPath:tmpPath toPath:targetPath error:NULL];
            runtimeLog(@"✅ [CDS] Zero 共享归档生成成功：%@", targetPath);
            return true;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:tmpPath error:NULL];
        if ([attrs fileSize] > 1024 * 1024) {
            [fm removeItemAtPath:targetPath error:NULL];
            [fm moveItemAtPath:tmpPath toPath:targetPath error:NULL];
            runtimeLog(@"✅ [CDS] Zero 共享归档生成成功（%llu bytes）", (unsigned long long)[attrs fileSize]);
            return true;
        }
        runtimeLog(@"⚠️ [CDS] Zero 共享归档生成失败（status=%d）", (int)status);
        return false;
#endif
    }
}

static void cdsAppendStatus(NSString *statusPath, NSString *stage) {
    if (![statusPath isKindOfClass:[NSString class]] || statusPath.length == 0 || !stage) return;
    NSString *line = [NSString stringWithFormat:@"[%.3f] %@\n", [[NSDate date] timeIntervalSince1970], stage];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    int fd = open(statusPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        write(fd, data.bytes, data.length);
        close(fd);
    }
}

/// 供独立无界面 LiveProcess 子进程调用的一次性 Zero AppCDS 生成入口。
__attribute__((visibility("default")))
int GnoixTvboxZeroDumpCDSMain(const char *configJSON, int jitEnabled, int hasTXM) {
    (void)jitEnabled;
    (void)hasTXM;
    @autoreleasepool {
        if (!configJSON) return 1;
        NSData *data = [[NSString stringWithUTF8String:configJSON] dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        NSString *resPath = cfg[@"resourcePath"];
        NSString *storageRoot = cfg[@"storageRoot"];
        NSString *cacheDir = cfg[@"cacheDir"];
        NSString *archivePath = cfg[@"archivePath"];
        NSString *statusPath = cfg[@"statusFilePath"];
        if (storageRoot.length > 0 || cacheDir.length > 0) {
            TVAppleRuntimeSetStoragePaths(storageRoot.UTF8String, cacheDir.UTF8String);
        }
        if (resPath.length == 0 || archivePath.length == 0) {
            cdsAppendStatus(statusPath, @"cds_dump_invalid_args");
            return 2;
        }
        cdsAppendStatus(statusPath, @"cds_dump_begin");
        bool ok = TVAppleRuntimeDumpCDS(resPath.UTF8String, archivePath.UTF8String);
        cdsAppendStatus(statusPath, ok ? @"cds_dump_ok" : @"cds_dump_failed");
        return ok ? 0 : 3;
    }
}

#if !defined(TVBOX_RUNTIME_STUB_NATIVE) || !TVBOX_RUNTIME_STUB_NATIVE
// 须在持有 startLock 时调用；若本次完成了 JNI_CreateJavaVM，则通过 outEnv 返回已 attach 到当前线程的 JNIEnv*。
static char *ensureRuntimeLocked(const char *resourcePath, JNIEnv **outEnv) {
    if (outEnv) *outEnv = NULL;
    if (runtimeVM) {
        return NULL;
    }

    NSString *root = @(resourcePath);
    NSString *cache = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!cache || cache.length == 0) cache = NSTemporaryDirectory();

    runtimeLog(@"正在启动本机 OpenJDK Zero 运行时（资源目录：%@）", root);

    NSString *host = [root stringByAppendingPathComponent:@"JavaHost"];
    NSString *bindingsJar = [host stringByAppendingPathComponent:@"apple-bindings.jar"];
    NSString *hostJar = [host stringByAppendingPathComponent:@"host.jar"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:bindingsJar] || ![fm fileExistsAtPath:hostJar]) {
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        runtimeLog(@"缺少 JavaHost 资源文件：%@ 或 %@", bindingsJar, hostJar);
        return failure("插件缺少 JavaHost 核心资源文件");
    }

    NSString *classpath = [NSString stringWithFormat:@"%@:%@", bindingsJar, hostJar];
    NSArray<NSString *> *libFiles = [[fm contentsOfDirectoryAtPath:[host stringByAppendingPathComponent:@"lib"] error:NULL]
                                     sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *file in libFiles) {
        if ([file.pathExtension isEqualToString:@"jar"]) {
            classpath = [classpath stringByAppendingFormat:@":%@/lib/%@", host, file];
        }
    }

    unsigned long long wanted = heapLimit();
    unsigned long long megabytes = fittedHeap(wanted);
    runtimeLog(@"探测 Java 堆上限：%llu MB（期望 %llu MB）", megabytes, wanted);
    if (megabytes == 0) {
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        runtimeLog(@"没有足够的连续虚拟地址空间用于启动 JVM 堆");
        return failure("可用连续内存不足，无法启动本机 JVM 运行时");
    }
    pthread_mutex_lock(&stateLock);
    activeHeapLimitMB = megabytes;
    pthread_mutex_unlock(&stateLock);

    NSString *heap = [NSString stringWithFormat:@"-Xmx%llum", megabytes];
    NSString *metaspace = [NSString stringWithFormat:@"-XX:MaxMetaspaceSize=%um", megabytes >= 512 ? 320u : 256u];
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *errorFile = [cache stringByAppendingPathComponent:[NSString stringWithFormat:@"tvbox-embedded-jvm-fatal-%@_%@-%%p.log",
                                                                 info[@"CFBundleShortVersionString"] ?: @"0",
                                                                 info[@"CFBundleVersion"] ?: @"0"]];

    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithArray:@[
        heap,
        @"-Xms32m",
        [@"-XX:ErrorFile=" stringByAppendingString:errorFile],
        @"-XX:+DisplayVMOutputToStderr",
        @"-XX:-CreateCoredumpOnCrash",
        @"-Xss2m",
        @"-XX:CompressedClassSpaceSize=128m",
        metaspace,
        @"-XX:+UseSerialGC",
        @"-XX:MinHeapFreeRatio=10",
        @"-XX:MaxHeapFreeRatio=30",
        @"-XX:-ShrinkHeapInSteps",
        @"-XX:+DisableAttachMechanism",
        @"-Xrs",
        @"--add-opens=java.base/java.lang=ALL-UNNAMED",
        @"--add-opens=java.base/sun.net.www.protocol.jar=ALL-UNNAMED",
        @"--enable-native-access=ALL-UNNAMED",
        @"-Dorg.slf4j.simpleLogger.defaultLogLevel=error",
        @"-Dstderr.encoding=UTF-8",
        [@"-Duser.timezone=" stringByAppendingString:NSTimeZone.localTimeZone.name],
        [@"-Djava.home=" stringByAppendingString:[root stringByAppendingPathComponent:@"lib"]],
        [@"-Djava.class.path=" stringByAppendingString:classpath],
        [@"-Djava.io.tmpdir=" stringByAppendingString:NSTemporaryDirectory()]
    ]];

    BOOL usingCDS = NO;
    NSString *archivePath = cdsArchivePathForRuntime(resourcePath, megabytes);
    NSDictionary *archiveAttrs = [fm attributesOfItemAtPath:archivePath error:NULL];
    if (archiveAttrs && [archiveAttrs fileSize] > 1024 * 1024) {
        [arguments addObject:@"-Xshare:auto"];
        [arguments addObject:[@"-XX:SharedArchiveFile=" stringByAppendingString:archivePath]];
        usingCDS = YES;
        runtimeLog(@"⚡️ 检测到 Zero AppCDS 归档，启用共享类加速：%@ (%llu MB)",
                   archivePath.lastPathComponent, (unsigned long long)([archiveAttrs fileSize] / (1024 * 1024)));
    }

    NSUInteger argCount = arguments.count;
    JavaVMOption *options = calloc(argCount + 2, sizeof(JavaVMOption));
    if (!options) {
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        return failure("内存不足，无法初始化 JVM 参数");
    }
    for (NSUInteger i = 0; i < argCount; i++) {
        options[i].optionString = (char *)arguments[i].UTF8String;
        options[i].extraInfo = NULL;
    }
    options[argCount] = (JavaVMOption){.optionString = "abort", .extraInfo = (void *)abortHook};
    options[argCount + 1] = (JavaVMOption){.optionString = "exit", .extraInfo = (void *)exitHook};

    JavaVMInitArgs init = {
        .version = JNI_VERSION_1_8,
        .nOptions = (jint)(argCount + 2),
        .options = options,
        .ignoreUnrecognized = JNI_FALSE
    };

    struct sigaction beforeVM[faultSignalCount];
    for (int i = 0; i < faultSignalCount; i++) {
        sigaction(faultSignals[i], NULL, &beforeVM[i]);
    }

    JNIEnv *env = NULL;
    jint status = JNI_CreateJavaVM(&runtimeVM, (void **)&env, &init);
    free(options);

    if (status != JNI_OK || !runtimeVM) {
        runtimeVM = NULL;
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        runtimeLog(@"JNI_CreateJavaVM 失败，状态码：%d", (int)status);
        return failure("启动本机 JVM 运行时失败（JNI_CreateJavaVM）");
    }

    leaveFaultsToTheSystem(beforeVM);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGXFSZ, SIG_IGN);
    redirectJavaStreamsToFile(env);

    jclass local = (*env)->FindClass(env, "tvbox/runtime/AppleBootstrap");
    if (local) {
        bootstrap = (*env)->NewGlobalRef(env, local);
        (*env)->DeleteLocalRef(env, local);
    }
    if (bootstrap) {
        requestMethod = (*env)->GetStaticMethodID(env, bootstrap, "request", "(Ljava/lang/String;)Ljava/lang/String;");
    }
    if (!bootstrap || !requestMethod || (*env)->ExceptionCheck(env)) {
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
        }
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        runtimeLog(@"找不到 tvbox/runtime/AppleBootstrap.request 方法");
        return failure("初始化 AppleBootstrap 入口失败");
    }

    pthread_mutex_lock(&stateLock);
    runtimeStarted = YES;
    cdsActive = usingCDS;
    pthread_mutex_unlock(&stateLock);
    watchMemoryPressure(resourcePath);
    runtimeLog(@"本机 OpenJDK Zero 运行时启动成功（-Xmx%lluM, cds=%@）", megabytes, usingCDS ? @"YES" : @"NO");
    if (outEnv) *outEnv = env;
    return NULL;
}
#endif

bool TVAppleRuntimeEnsureStarted(const char *resourcePath) {
    @autoreleasepool {
        if (!resourcePath) return false;
#if defined(TVBOX_RUNTIME_STUB_NATIVE) && TVBOX_RUNTIME_STUB_NATIVE
        (void)resourcePath;
        return false;
#else
        if (TVAppleRuntimeHasFailed()) return false;
        if (TVAppleRuntimeIsStarted()) return true;

        JNIEnv *env = NULL;
        pthread_mutex_lock(&startLock);
        char *err = ensureRuntimeLocked(resourcePath, &env);
        JavaVM *vm = runtimeVM;
        pthread_mutex_unlock(&startLock);

        if (err) {
            free(err);
            return false;
        }
        // JNI_CreateJavaVM 会将当前线程自动 attach 到 JVM；预启动线程返回前须 detach，避免残留线程表项。
        if (env && vm) {
            (*vm)->DetachCurrentThread(vm);
        }
        return TVAppleRuntimeIsStarted();
#endif
    }
}

void TVAppleRuntimeTrimIfStarted(const char *resourcePath) {
    if (!resourcePath) return;
    if (!TVAppleRuntimeIsStarted() || TVAppleRuntimeHasFailed()) return;
    // 在独立大栈线程中执行 trim，避免调用方在默认 512KB GCD 线程触发 JNI 栈溢出。
    NSString *resources = @(resourcePath);
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        char *result = TVAppleRuntimeRequest(resources.UTF8String, "{\"command\":\"trim\"}");
        if (result) free(result);
    }];
    thread.name = @"tvbox-jvm-trim";
    thread.stackSize = 8 * 1024 * 1024;
    [thread start];
}

char *TVAppleRuntimeRequest(const char *resourcePath, const char *requestJSON) {
    @autoreleasepool {
        if (!resourcePath || !requestJSON) {
            return failure("参数无效：resourcePath 或 requestJSON 为空");
        }
#if defined(TVBOX_RUNTIME_STUB_NATIVE) && TVBOX_RUNTIME_STUB_NATIVE
        (void)startLock;
        (void)requestFailure;
        (void)abortHook;
        (void)exitHook;
        (void)leaveFaultsToTheSystem;
        (void)watchMemoryPressure;
        (void)fittedHeap;
        (void)stub_CreateJavaVM;
        return failure("当前为语法检查桩构建，未链接 libTVAppleRuntime.a");
#else
        if (TVAppleRuntimeHasFailed()) {
            return failure("本地 JVM 运行时已失败，请重启 Gnoix 后重试");
        }
        JNIEnv *env = NULL;
        pthread_mutex_lock(&startLock);
        char *startError = ensureRuntimeLocked(resourcePath, &env);
        pthread_mutex_unlock(&startLock);
        if (startError) {
            return startError;
        }

        if (!env && (*runtimeVM)->AttachCurrentThread(runtimeVM, (void **)&env, NULL) != JNI_OK) {
            return failure("无法将工作线程附加到 JVM");
        }
        if ((*env)->ExceptionCheck(env) || !requestMethod) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
            pthread_mutex_lock(&stateLock);
            failed = YES;
            pthread_mutex_unlock(&stateLock);
            return failure("JVM 运行时异常，无法处理请求");
        }
        char *result = performRequest(env, requestJSON);
        (*runtimeVM)->DetachCurrentThread(runtimeVM);
        return result;
#endif
    }
}
