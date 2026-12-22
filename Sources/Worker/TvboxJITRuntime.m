//
//  TvboxJITRuntime.m
//  TvboxRuntimePlugin (HotSpot 21 JIT Worker)
//
//  SPDX-License-Identifier: GPL-3.0-only
//  供独立无界面 LiveProcess 子进程加载的 OpenJDK 21 HotSpot 真 JIT 原生桥接：
//  - 动态 dlopen HotSpot21/lib/server/libjvm.dylib 与 headless JDK dylibs
//  - 动态 dlopen HotSpot21/libTvboxNativeBridges.dylib（Unicorn/Capstone/Keystone/JNA/libffi）
//  - iOS 26+ TXM 启用 -XX:+MirrorMappedCodeCache，并在 JNI_CreateJavaVM 返回后执行 JIT26Detach (brk #0xf00d, x16=0)
//  - 保留 HotSpot 自身的 SIGSEGV/SIGBUS 信号处理器（用于隐式 NPE 检查与 safepoint poll）
//

#import <Foundation/Foundation.h>
#import "../Native/TvboxAppleRuntime.h"

#include <dlfcn.h>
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
#include <jni.h>

typedef jint (*CreateJavaVMFn)(JavaVM **pvm, void **penv, void *args);

static pthread_mutex_t startLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t stateLock = PTHREAD_MUTEX_INITIALIZER;

static JavaVM *runtimeVM = NULL;
static jclass bootstrap = NULL;
static jmethodID requestMethod = NULL;
static void *jvmHandle = NULL;
static void *bridgesHandle = NULL;
static CreateJavaVMFn createJavaVMFn = NULL;

static BOOL runtimeStarted = NO;
static BOOL failed = NO;
static BOOL cdsActive = NO;
static BOOL g_hasTXM = NO;
static BOOL g_jitEnabled = NO;
static unsigned long long activeHeapLimitMB = 0;
static NSString *lastErrorMessage = @"";
static NSString *customStorageRoot = nil;
static NSString *customCacheDir = nil;

static NSString *effectiveCacheDirectory(void) {
    pthread_mutex_lock(&stateLock);
    NSString *overrideDir = customCacheDir;
    pthread_mutex_unlock(&stateLock);
    if (overrideDir.length > 0) return overrideDir;
    NSString *cache = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return (cache && cache.length > 0) ? cache : NSTemporaryDirectory();
}

static NSString *effectiveStorageRoot(void) {
    pthread_mutex_lock(&stateLock);
    NSString *overrideRoot = customStorageRoot;
    pthread_mutex_unlock(&stateLock);
    if (overrideRoot.length > 0) return overrideRoot;
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [(appSupport && appSupport.length > 0) ? appSupport : effectiveCacheDirectory()
            stringByAppendingPathComponent:@"GnoixTvboxRuntime"];
}

static NSString *runtimeLogFilePath(void) {
    return [effectiveCacheDirectory() stringByAppendingPathComponent:@"tvbox-runtime.log"];
}

static NSString *javaLogFilePath(void) {
    return [effectiveCacheDirectory() stringByAppendingPathComponent:@"tvbox-java.log"];
}

static BOOL appendDataToPath(NSString *path, NSData *data) {
    if (!path.length || !data.length) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];
    if (![fm fileExistsAtPath:path]) {
        if ([data writeToFile:path atomically:YES]) {
            return YES;
        }
    } else {
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        if (handle) {
            BOOL ok = NO;
            @try {
                [handle seekToEndOfFile];
                [handle writeData:data];
                ok = YES;
            } @catch (NSException *ignored) {}
            [handle closeFile];
            if (ok) return YES;
        }
    }
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        ssize_t written = write(fd, data.bytes, data.length);
        close(fd);
        return written == (ssize_t)data.length;
    }
    return NO;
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

    NSLog(@"[TvboxJIT] %@", message);

    static pthread_mutex_t logLock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&logLock);
    @autoreleasepool {
        NSString *logPath = runtimeLogFilePath();
        trimLogFileInPlace(logPath, 512 * 1024, 256 * 1024, @"tvbox-runtime.previous.log");
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
        NSString *line = [NSString stringWithFormat:@"%@ [JIT] %@\n", [df stringFromDate:[NSDate date]], message];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (data) {
            if (!appendDataToPath(logPath, data)) {
                NSString *fallbackLogs = [[effectiveStorageRoot() stringByAppendingPathComponent:@"logs"]
                                          stringByAppendingPathComponent:@"tvbox-worker.log"];
                if (!appendDataToPath(fallbackLogs, data)) {
                    NSString *legacyFallback = [effectiveStorageRoot() stringByAppendingPathComponent:@"tvbox-worker.log"];
                    appendDataToPath(legacyFallback, data);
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
    if (!data) return strdup("{\"error\":\"无法序列化错误响应\"}");
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return text.UTF8String ? strdup(text.UTF8String) : strdup("{\"error\":\"UTF-8 转换失败\"}");
}

static char *failure(const char *message) {
    NSString *nsMsg = message ? @(message) : @"未知错误";
    setLastError(nsMsg);
    return errorResponse(@{@"error": nsMsg});
}

static char *requestFailure(const char *message) {
    NSString *nsMsg = message ? @(message) : @"请求执行失败";
    setLastError(nsMsg);
    return errorResponse(@{@"error": nsMsg, @"errorCode": @"jit_request"});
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
    unsigned long long megabytes = available / 3 / (1024 * 1024);
    if (megabytes < 256) megabytes = 256;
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
    for (; megabytes >= 128; megabytes -= 64) {
        if (canReserveHeap(megabytes)) return megabytes;
    }
    return 0;
}

static void abortHook(void) {
    runtimeLog(@"HotSpot 21 JVM 触发致命错误（abortHook）");
    abort();
}

static void exitHook(jint code) {
    runtimeLog(@"Java 代码调用了 System.exit(%d)，已拦截并 abort", (int)code);
    abort();
}

static void triggerTXMDetachIfNeeded(void) {
#if defined(__aarch64__) && TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
    if (g_hasTXM) {
        runtimeLog(@"🔌 正在通知宿主 TXM 调试器安全脱离（JIT26Detach）...");
        __asm__ volatile(
            "mov x16, #0\n"
            "brk #0xf00d\n"
            ::: "x16", "memory"
        );
        runtimeLog(@"✅ TXM 调试器已脱离，HotSpot 21 现以零调试开销全速运行");
    }
#endif
}

static void watchMemoryPressure(const char *resourcePath) {
    static dispatch_source_t source = nil;
    if (source != nil) return;
    NSString *resources = @(resourcePath);
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                                    DISPATCH_MEMORYPRESSURE_CRITICAL,
                                    queue);
    dispatch_source_set_event_handler(source, ^{
        static CFAbsoluteTime lastTrim = 0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (lastTrim > 0 && now - lastTrim < 60.0) return;
        lastTrim = now;
        runtimeLog(@"收到系统严重内存告警，准备触发 HotSpot trim");
        TVAppleRuntimeTrimIfStarted(resources.UTF8String);
    });
    dispatch_resume(source);
}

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
    if (!requestText || requestText.length > INT_MAX) return requestFailure("插件请求包含无效文本");
    NSUInteger length = requestText.length;
    unichar *characters = malloc((length + 1) * sizeof(unichar));
    if (!characters) return requestFailure("内存不足，无法构造 JVM 请求");
    [requestText getCharacters:characters range:NSMakeRange(0, length)];
    jstring input = (*env)->NewString(env, (const jchar *)characters, (jsize)length);
    free(characters);
    if (!input) {
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionDescribe(env); (*env)->ExceptionClear(env); }
        return requestFailure("无法创建 JVM 请求字符串");
    }
    jstring output = (jstring)(*env)->CallStaticObjectMethod(env, bootstrap, requestMethod, input);
    (*env)->DeleteLocalRef(env, input);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        if (output) (*env)->DeleteLocalRef(env, output);
        return requestFailure("HotSpot JVM 执行请求时抛出未捕获异常");
    }
    if (!output) return requestFailure("HotSpot JVM 未返回响应");
    jsize outputLength = (*env)->GetStringLength(env, output);
    const jchar *outputCharacters = (*env)->GetStringChars(env, output, NULL);
    char *result = NULL;
    if (outputCharacters) {
        NSString *text = stringFromJava(outputCharacters, outputLength);
        result = text.UTF8String ? strdup(text.UTF8String) : requestFailure("JVM 响应转换 UTF-8 失败");
        (*env)->ReleaseStringChars(env, output, outputCharacters);
    } else {
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionDescribe(env); (*env)->ExceptionClear(env); }
        result = requestFailure("无法读取 JVM 响应字符串");
    }
    (*env)->DeleteLocalRef(env, output);
    return result;
}

static BOOL tryRedirectJavaStreamsToPath(JNIEnv *env, NSString *logPath, NSString **outFailureReason) {
    if (outFailureReason) *outFailureReason = nil;
    if (!logPath.length) {
        if (outFailureReason) *outFailureReason = @"路径为空";
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[logPath stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];
    trimLogFileInPlace(logPath, 512 * 1024, 256 * 1024, @"tvbox-java.previous.log");

    jclass fosClass = (*env)->FindClass(env, "java/io/FileOutputStream");
    jclass psClass = (*env)->FindClass(env, "java/io/PrintStream");
    jclass sysClass = (*env)->FindClass(env, "java/lang/System");
    if (!fosClass || !psClass || !sysClass) {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        if (outFailureReason) *outFailureReason = @"找不到基础 IO/System 类";
        return NO;
    }
    jmethodID fosInit = (*env)->GetMethodID(env, fosClass, "<init>", "(Ljava/lang/String;Z)V");
    jmethodID psInit = (*env)->GetMethodID(env, psClass, "<init>", "(Ljava/io/OutputStream;ZLjava/lang/String;)V");
    jmethodID setOut = (*env)->GetStaticMethodID(env, sysClass, "setOut", "(Ljava/io/PrintStream;)V");
    jmethodID setErr = (*env)->GetStaticMethodID(env, sysClass, "setErr", "(Ljava/io/PrintStream;)V");
    jstring jPath = (*env)->NewStringUTF(env, logPath.UTF8String);
    jstring jCharset = (*env)->NewStringUTF(env, "UTF-8");
    BOOL success = NO;
    if (fosInit && psInit && setOut && setErr && jPath && jCharset) {
        jobject fos = (*env)->NewObject(env, fosClass, fosInit, jPath, JNI_TRUE);
        if (fos && !(*env)->ExceptionCheck(env)) {
            jobject ps = (*env)->NewObject(env, psClass, psInit, fos, JNI_TRUE, jCharset);
            if (ps && !(*env)->ExceptionCheck(env)) {
                (*env)->CallStaticVoidMethod(env, sysClass, setOut, ps);
                (*env)->CallStaticVoidMethod(env, sysClass, setErr, ps);
                if (!(*env)->ExceptionCheck(env)) {
                    success = YES;
                }
                (*env)->DeleteLocalRef(env, ps);
            }
            (*env)->DeleteLocalRef(env, fos);
        }
    }
    if ((*env)->ExceptionCheck(env)) {
        jthrowable ex = (*env)->ExceptionOccurred(env);
        (*env)->ExceptionClear(env);
        if (outFailureReason) {
            NSString *desc = nil;
            if (ex) {
                jclass exCls = (*env)->GetObjectClass(env, ex);
                jmethodID toStr = exCls ? (*env)->GetMethodID(env, exCls, "toString", "()Ljava/lang/String;") : NULL;
                if (toStr) {
                    jstring jDesc = (jstring)(*env)->CallObjectMethod(env, ex, toStr);
                    if (jDesc && !(*env)->ExceptionCheck(env)) {
                        const char *utf = (*env)->GetStringUTFChars(env, jDesc, NULL);
                        if (utf) {
                            desc = @(utf);
                            (*env)->ReleaseStringUTFChars(env, jDesc, utf);
                        }
                        (*env)->DeleteLocalRef(env, jDesc);
                    } else if ((*env)->ExceptionCheck(env)) {
                        (*env)->ExceptionClear(env);
                    }
                }
                if (exCls) (*env)->DeleteLocalRef(env, exCls);
                (*env)->DeleteLocalRef(env, ex);
            }
            *outFailureReason = desc.length > 0 ? desc : @"FileOutputStream 构造或重定向抛出异常";
        }
    } else if (!success && outFailureReason) {
        *outFailureReason = @"JNI 方法解析失败";
    }
    if (jPath) (*env)->DeleteLocalRef(env, jPath);
    if (jCharset) (*env)->DeleteLocalRef(env, jCharset);
    (*env)->DeleteLocalRef(env, fosClass);
    (*env)->DeleteLocalRef(env, psClass);
    (*env)->DeleteLocalRef(env, sysClass);
    return success;
}

static void redirectJavaStreamsToFile(JNIEnv *env) {
    NSString *primaryPath = javaLogFilePath();
    NSString *reason = nil;
    if (tryRedirectJavaStreamsToPath(env, primaryPath, &reason)) {
        runtimeLog(@"✅ 已将 HotSpot Java 输出重定向至 %@", primaryPath);
        return;
    }
    runtimeLog(@"⚠️ 重定向 Java 输出至 %@ 失败：%@", primaryPath, reason ?: @"未知原因");

    NSString *fallbackPath = [[effectiveStorageRoot() stringByAppendingPathComponent:@"logs"]
                              stringByAppendingPathComponent:@"tvbox-java.log"];
    if (![fallbackPath isEqualToString:primaryPath]) {
        NSString *fbReason = nil;
        if (tryRedirectJavaStreamsToPath(env, fallbackPath, &fbReason)) {
            runtimeLog(@"✅ 已将 HotSpot Java 输出回退重定向至 %@", fallbackPath);
        } else {
            runtimeLog(@"❌ 回退重定向 Java 输出至 %@ 仍失败：%@", fallbackPath, fbReason ?: @"未知原因");
        }
    }
}

static bool loadHotSpotAndBridgesLocked(NSString *hotspotDir) {
    if (jvmHandle && createJavaVMFn) return true;

    NSString *jvmPath = [hotspotDir stringByAppendingPathComponent:@"lib/server/libjvm.dylib"];
    runtimeLog(@"正在 dlopen HotSpot 21 libjvm: %@", jvmPath);
    jvmHandle = dlopen(jvmPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!jvmHandle) {
        const char *err = dlerror();
        runtimeLog(@"❌ dlopen libjvm.dylib 失败: %s", err ? err : "unknown");
        return false;
    }

    createJavaVMFn = (CreateJavaVMFn)dlsym(jvmHandle, "JNI_CreateJavaVM");
    if (!createJavaVMFn) {
        runtimeLog(@"❌ dlsym JNI_CreateJavaVM 失败");
        return false;
    }

    NSString *libDir = [hotspotDir stringByAppendingPathComponent:@"lib"];
    NSArray<NSString *> *coreDylibs = @[
        @"libverify.dylib",
        @"libjimage.dylib",
        @"libjava.dylib",
        @"libzip.dylib",
        @"libnet.dylib",
        @"libnio.dylib",
        @"libextnet.dylib",
        @"libprefs.dylib",
        @"libsyslookup.dylib",
        @"libmanagement.dylib",
        @"libmanagement_ext.dylib",
        @"libmanagement_agent.dylib",
        @"libjaas.dylib",
        @"libj2gss.dylib",
        @"libj2pkcs11.dylib",
        @"librmi.dylib"
    ];
    for (NSString *name in coreDylibs) {
        NSString *p = [libDir stringByAppendingPathComponent:name];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            void *h = dlopen(p.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
            if (!h) {
                runtimeLog(@"⚠️ 预载 %@ 失败: %s", name, dlerror() ?: "unknown");
            }
        }
    }

    NSString *bridgesPath = [hotspotDir stringByAppendingPathComponent:@"libTvboxNativeBridges.dylib"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:bridgesPath]) {
        bridgesHandle = dlopen(bridgesPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        if (!bridgesHandle) {
            runtimeLog(@"⚠️ 加载 libTvboxNativeBridges.dylib 失败: %s", dlerror() ?: "unknown");
        } else {
            runtimeLog(@"✅ 已加载 libTvboxNativeBridges.dylib (Unicorn/Capstone/Keystone/JNA)");
        }
    }
    return true;
}

void TVAppleRuntimeConfigureJIT(int jitEnabled, int hasTXM) {
    pthread_mutex_lock(&stateLock);
    g_jitEnabled = jitEnabled != 0;
    g_hasTXM = hasTXM != 0;
    pthread_mutex_unlock(&stateLock);
}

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

bool TVAppleRuntimeIsCDSActive(void) {
    pthread_mutex_lock(&stateLock);
    bool value = cdsActive;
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
    @autoreleasepool { return strdup(runtimeLogFilePath().UTF8String ?: ""); }
}

char *TVAppleRuntimeCopyJavaLogPath(void) {
    @autoreleasepool { return strdup(javaLogFilePath().UTF8String ?: ""); }
}

void TVAppleRuntimeAppendLog(const char *message) {
    if (!message || message[0] == '\0') return;
    @autoreleasepool {
        NSString *text = [NSString stringWithUTF8String:message];
        if (!text) text = [NSString stringWithCString:message encoding:NSISOLatin1StringEncoding];
        if (text.length > 0) runtimeLog(@"%@", text);
    }
}

void TVAppleRuntimeSetStoragePaths(const char *storageRoot, const char *cacheDir) {
    pthread_mutex_lock(&stateLock);
    customStorageRoot = (storageRoot && storageRoot[0] != '\0') ? [@(storageRoot) copy] : nil;
    customCacheDir = (cacheDir && cacheDir[0] != '\0') ? [@(cacheDir) copy] : nil;
    pthread_mutex_unlock(&stateLock);
}

const char *TVAppleRuntimeEngineMode(void) {
    return "on-device-jit";
}

const char *TVAppleRuntimeVMName(void) {
    return "OpenJDK 21 HotSpot (JIT)";
}

bool TVAppleRuntimeDumpCDS(const char *resourcePath, const char *archivePath) {
    @autoreleasepool {
        if (!resourcePath || !archivePath || archivePath[0] == '\0') return false;
        if (!g_jitEnabled) {
            runtimeLog(@"⚠️ [CDS] 当前子进程未启用 JIT，跳过 HotSpot 21 AppCDS 生成");
            return false;
        }
        NSString *root = @(resourcePath);
        NSString *targetPath = @(archivePath);
        NSString *hotspotDir = [root stringByAppendingPathComponent:@"HotSpot21"];
        const char *stagedHSC = getenv("GNOIX_WORKER_HOTSPOT_DIR");
        if (stagedHSC && stagedHSC[0] != '\0') {
            NSString *stagedHS = @(stagedHSC);
            if ([[NSFileManager defaultManager] fileExistsAtPath:[stagedHS stringByAppendingPathComponent:@"lib/server/libjvm.dylib"]]) {
                hotspotDir = stagedHS;
            }
        }
        NSString *host = [root stringByAppendingPathComponent:@"JavaHost"];
        NSString *bindingsJar = [host stringByAppendingPathComponent:@"apple-bindings.jar"];
        NSString *hostJar = [host stringByAppendingPathComponent:@"host.jar"];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:bindingsJar] || ![fm fileExistsAtPath:hostJar] ||
            ![fm fileExistsAtPath:[hotspotDir stringByAppendingPathComponent:@"lib/server/libjvm.dylib"]]) {
            runtimeLog(@"⚠️ [CDS] 缺少 HotSpot21 或 JavaHost 资源，无法生成归档");
            return false;
        }

        pthread_mutex_lock(&startLock);
        bool loaded = loadHotSpotAndBridgesLocked(hotspotDir);
        pthread_mutex_unlock(&startLock);
        if (!loaded || !createJavaVMFn) {
            runtimeLog(@"⚠️ [CDS] 加载 HotSpot21 libjvm.dylib 失败");
            return false;
        }

        setenv("JAVA_HOME", hotspotDir.fileSystemRepresentation, 1);
        [fm createDirectoryAtPath:[targetPath stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:NULL];
        [fm removeItemAtPath:targetPath error:NULL];

        unsigned long long megabytes = fittedHeap(heapLimit());
        if (megabytes == 0) {
            runtimeLog(@"⚠️ [CDS] 可用连续地址空间不足");
            return false;
        }

        NSString *classpath = [NSString stringWithFormat:@"%@:%@", bindingsJar, hostJar];
        NSArray<NSString *> *libFiles = [[fm contentsOfDirectoryAtPath:[host stringByAppendingPathComponent:@"lib"] error:NULL]
                                         sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *file in libFiles) {
            if ([file.pathExtension isEqualToString:@"jar"]) {
                classpath = [classpath stringByAppendingFormat:@":%@/lib/%@", host, file];
            }
        }

        runtimeLog(@"📦 [CDS] 开始为 HotSpot 21 生成共享归档：%@ (-Xmx%lluM, TXM=%d)",
                   targetPath.lastPathComponent, megabytes, g_hasTXM ? 1 : 0);

        NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithArray:@[
            [NSString stringWithFormat:@"-Xmx%llum", megabytes],
            @"-Xms32m",
            @"-Xss2m",
            @"-XX:ReservedCodeCacheSize=64m",
            @"-XX:+TieredCompilation",
            @"-XX:CompressedClassSpaceSize=128m",
            [NSString stringWithFormat:@"-XX:MaxMetaspaceSize=%um", megabytes >= 512 ? 320u : 256u],
            @"-XX:+UseG1GC",
            @"-XX:+DisableAttachMechanism",
            @"-Xrs",
            @"-Xshare:dump",
            [@"-XX:SharedArchiveFile=" stringByAppendingString:targetPath],
            [@"-Djava.home=" stringByAppendingString:hotspotDir],
            [@"-Djava.library.path=" stringByAppendingFormat:@"%@/lib:%@", hotspotDir, hotspotDir],
            [@"-Djava.class.path=" stringByAppendingString:classpath],
            [@"-Djava.io.tmpdir=" stringByAppendingString:NSTemporaryDirectory()]
        ]];
        NSString *classlistPath = [hotspotDir stringByAppendingPathComponent:@"lib/classlist"];
        if ([fm fileExistsAtPath:classlistPath]) {
            [arguments addObject:[@"-XX:SharedClassListFile=" stringByAppendingString:classlistPath]];
        }
        if (g_hasTXM) {
            [arguments addObject:@"-XX:+MirrorMappedCodeCache"];
        }

        // 仅安装 abortHook，不安装 exitHook，以便 HotSpot -Xshare:dump 完成后 vm_exit(0) 正常退出。
        NSUInteger argCount = arguments.count;
        JavaVMOption *options = calloc(argCount + 1, sizeof(JavaVMOption));
        if (!options) return false;
        for (NSUInteger i = 0; i < argCount; i++) {
            options[i].optionString = (char *)arguments[i].UTF8String;
            options[i].extraInfo = NULL;
        }
        options[argCount] = (JavaVMOption){.optionString = "abort", .extraInfo = (void *)abortHook};

        JavaVMInitArgs init = {
            .version = JNI_VERSION_1_8,
            .nOptions = (jint)(argCount + 1),
            .options = options,
            .ignoreUnrecognized = JNI_TRUE
        };
        JavaVM *dumpVM = NULL;
        JNIEnv *dumpEnv = NULL;
        jint status = createJavaVMFn(&dumpVM, (void **)&dumpEnv, &init);
        free(options);

        NSDictionary *attrs = [fm attributesOfItemAtPath:targetPath error:NULL];
        if (attrs && [attrs fileSize] > 1024 * 1024) {
            runtimeLog(@"✅ [CDS] HotSpot 21 共享归档生成成功（%llu bytes）", (unsigned long long)[attrs fileSize]);
            return true;
        }
        runtimeLog(@"⚠️ [CDS] HotSpot 21 共享归档生成失败（status=%d）", (int)status);
        return false;
    }
}

static void hsCdsAppendStatus(NSString *statusPath, NSString *stage) {
    if (![statusPath isKindOfClass:[NSString class]] || statusPath.length == 0 || !stage) return;
    NSString *line = [NSString stringWithFormat:@"[%.3f] %@\n", [[NSDate date] timeIntervalSince1970], stage];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    int fd = open(statusPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        (void)write(fd, data.bytes, data.length);
        close(fd);
    }
}

/// 供独立无界面 LiveProcess 子进程调用的一次性 HotSpot 21 AppCDS 生成入口（零 GnoixPluginKit 依赖）。
__attribute__((visibility("default")))
int GnoixTvboxHotSpotDumpCDSMain(const char *configJSON, int jitEnabled, int hasTXM) {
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
        TVAppleRuntimeConfigureJIT(jitEnabled, hasTXM);
        if (resPath.length == 0 || archivePath.length == 0) {
            hsCdsAppendStatus(statusPath, @"cds_dump_invalid_args");
            return 2;
        }
        if (jitEnabled == 0) {
            hsCdsAppendStatus(statusPath, @"cds_dump_no_jit");
            return 4;
        }
        hsCdsAppendStatus(statusPath, @"cds_dump_begin");
        __block bool ok = false;
        dispatch_semaphore_t sema = dispatch_semaphore_create(0);
        NSThread *thread = [[NSThread alloc] initWithBlock:^{
            ok = TVAppleRuntimeDumpCDS(resPath.UTF8String, archivePath.UTF8String);
            dispatch_semaphore_signal(sema);
        }];
        thread.name = @"tvbox-hs-cds-dump";
        thread.stackSize = 8 * 1024 * 1024;
        [thread start];
        dispatch_semaphore_wait(sema, DISPATCH_TIME_FOREVER);
        hsCdsAppendStatus(statusPath, ok ? @"cds_dump_ok" : @"cds_dump_failed");
        return ok ? 0 : 3;
    }
}

static char *ensureRuntimeLocked(const char *resourcePath, JNIEnv **outEnv) {
    if (outEnv) *outEnv = NULL;
    if (runtimeVM) return NULL;

    if (!g_jitEnabled) {
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        return failure("当前子进程未启用 JIT，拒绝启动 HotSpot 21");
    }

    NSString *root = @(resourcePath);
    NSString *hotspotDir = [root stringByAppendingPathComponent:@"HotSpot21"];
    const char *stagedHSC = getenv("GNOIX_WORKER_HOTSPOT_DIR");
    if (stagedHSC && stagedHSC[0] != '\0') {
        NSString *stagedHS = @(stagedHSC);
        NSString *stagedJVM = [stagedHS stringByAppendingPathComponent:@"lib/server/libjvm.dylib"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:stagedJVM]) {
            hotspotDir = stagedHS;
            runtimeLog(@"📁 使用 LP 容器暂存的 HotSpot21 目录：%@", hotspotDir);
        }
    }
    NSString *host = [root stringByAppendingPathComponent:@"JavaHost"];
    NSString *bindingsJar = [host stringByAppendingPathComponent:@"apple-bindings.jar"];
    NSString *hostJar = [host stringByAppendingPathComponent:@"host.jar"];
    NSFileManager *fm = [NSFileManager defaultManager];

    if (![fm fileExistsAtPath:bindingsJar] || ![fm fileExistsAtPath:hostJar] ||
        ![fm fileExistsAtPath:[hotspotDir stringByAppendingPathComponent:@"lib/server/libjvm.dylib"]]) {
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        return failure("缺少 HotSpot21 或 JavaHost 资源文件");
    }

    if (!loadHotSpotAndBridgesLocked(hotspotDir)) {
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        return failure("动态加载 HotSpot21 libjvm.dylib 失败");
    }

    setenv("JAVA_HOME", hotspotDir.fileSystemRepresentation, 1);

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
    runtimeLog(@"🚀 正在启动 OpenJDK 21 HotSpot 真 JIT（堆上限=%llu MB, hasTXM=%d）", megabytes, g_hasTXM ? 1 : 0);
    if (megabytes == 0) {
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        return failure("可用连续地址空间不足，无法启动 HotSpot 21");
    }
    pthread_mutex_lock(&stateLock);
    activeHeapLimitMB = megabytes;
    pthread_mutex_unlock(&stateLock);

    NSString *cache = effectiveCacheDirectory();
    NSString *errorFile = [cache stringByAppendingPathComponent:@"tvbox-hotspot-fatal-%p.log"];
    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithArray:@[
        [NSString stringWithFormat:@"-Xmx%llum", megabytes],
        @"-Xms32m",
        @"-Xss2m",
        @"-XX:ReservedCodeCacheSize=64m",
        @"-XX:+TieredCompilation",
        @"-XX:CompressedClassSpaceSize=128m",
        [NSString stringWithFormat:@"-XX:MaxMetaspaceSize=%um", megabytes >= 512 ? 320u : 256u],
        @"-XX:+UseG1GC",
        @"-XX:+DisableAttachMechanism",
        [@"-XX:ErrorFile=" stringByAppendingString:errorFile],
        @"-XX:-CreateCoredumpOnCrash",
        @"-Xrs",
        @"--add-opens=java.base/java.lang=ALL-UNNAMED",
        @"--add-opens=java.base/sun.net.www.protocol.jar=ALL-UNNAMED",
        @"--enable-native-access=ALL-UNNAMED",
        @"-Dorg.slf4j.simpleLogger.defaultLogLevel=error",
        @"-Dstderr.encoding=UTF-8",
        @"-Djava.awt.headless=true",
        [@"-Duser.timezone=" stringByAppendingString:NSTimeZone.localTimeZone.name],
        [@"-Djava.home=" stringByAppendingString:hotspotDir],
        [@"-Djava.library.path=" stringByAppendingFormat:@"%@/lib:%@", hotspotDir, hotspotDir],
        [@"-Djava.class.path=" stringByAppendingString:classpath],
        [@"-Djava.io.tmpdir=" stringByAppendingString:NSTemporaryDirectory()]
    ]];

    if (g_hasTXM) {
        [arguments addObject:@"-XX:+MirrorMappedCodeCache"];
    }

    BOOL usingCDS = NO;
    NSString *cdsPath = [[effectiveStorageRoot() stringByAppendingPathComponent:@"cds"]
                         stringByAppendingPathComponent:[NSString stringWithFormat:@"hotspot21-%llum.jsa", megabytes]];
    NSDictionary *cdsAttrs = [fm attributesOfItemAtPath:cdsPath error:NULL];
    if (cdsAttrs && [cdsAttrs fileSize] > 1024 * 1024) {
        NSDate *cdsMtime = cdsAttrs[NSFileModificationDate];
        NSDate *jarMtime = [fm attributesOfItemAtPath:hostJar error:NULL][NSFileModificationDate];
        NSDate *jvmMtime = [fm attributesOfItemAtPath:[hotspotDir stringByAppendingPathComponent:@"lib/server/libjvm.dylib"] error:NULL][NSFileModificationDate];
        BOOL fresh = YES;
        if (cdsMtime && jarMtime && [cdsMtime compare:jarMtime] == NSOrderedAscending) fresh = NO;
        if (cdsMtime && jvmMtime && [cdsMtime compare:jvmMtime] == NSOrderedAscending) fresh = NO;
        if (fresh) {
            [arguments addObject:@"-Xshare:auto"];
            [arguments addObject:[@"-XX:SharedArchiveFile=" stringByAppendingString:cdsPath]];
            usingCDS = YES;
        } else {
            runtimeLog(@"ℹ️ 检测到旧版 HotSpot 21 AppCDS 归档已过期，本次跳过并等待后台重新生成");
        }
    }

    NSUInteger argCount = arguments.count;
    JavaVMOption *options = calloc(argCount + 2, sizeof(JavaVMOption));
    if (!options) {
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        return failure("内存不足，无法初始化 HotSpot 参数");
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
        .ignoreUnrecognized = JNI_TRUE
    };

    JNIEnv *env = NULL;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    jint status = createJavaVMFn(&runtimeVM, (void **)&env, &init);
    free(options);

    if (status != JNI_OK || !runtimeVM) {
        runtimeVM = NULL;
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        runtimeLog(@"❌ HotSpot 21 JNI_CreateJavaVM 失败，状态码：%d", (int)status);
        return failure("启动 OpenJDK 21 HotSpot 失败");
    }

    // 重要：不要覆盖 HotSpot 的 SIGSEGV/SIGBUS 处理器（隐式空指针检查与 safepoint poll 依赖它们）。
    signal(SIGPIPE, SIG_IGN);
    signal(SIGXFSZ, SIG_IGN);

    // CodeCache 已由 TXM 分配祝福完毕，立即通知宿主安全脱离调试器以获得零开销全速执行。
    triggerTXMDetachIfNeeded();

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
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionDescribe(env); (*env)->ExceptionClear(env); }
        pthread_mutex_lock(&stateLock);
        failed = YES;
        pthread_mutex_unlock(&stateLock);
        return failure("初始化 HotSpot AppleBootstrap 入口失败");
    }

    pthread_mutex_lock(&stateLock);
    runtimeStarted = YES;
    cdsActive = usingCDS;
    pthread_mutex_unlock(&stateLock);
    watchMemoryPressure(resourcePath);
    runtimeLog(@"✅ OpenJDK 21 HotSpot 真 JIT 启动成功（耗时 %.2fs, -Xmx%lluM, TXM=%d, CDS=%@）",
               CFAbsoluteTimeGetCurrent() - t0, megabytes, g_hasTXM ? 1 : 0, usingCDS ? @"YES" : @"NO");
    if (outEnv) *outEnv = env;
    return NULL;
}

bool TVAppleRuntimeEnsureStarted(const char *resourcePath) {
    @autoreleasepool {
        if (!resourcePath) return false;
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
        if (env && vm) {
            (*vm)->DetachCurrentThread(vm);
        }
        return TVAppleRuntimeIsStarted();
    }
}

void TVAppleRuntimeTrimIfStarted(const char *resourcePath) {
    if (!resourcePath || !TVAppleRuntimeIsStarted() || TVAppleRuntimeHasFailed()) return;
    NSString *resources = @(resourcePath);
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        char *result = TVAppleRuntimeRequest(resources.UTF8String, "{\"command\":\"trim\"}");
        if (result) free(result);
    }];
    thread.name = @"tvbox-hotspot-trim";
    thread.stackSize = 8 * 1024 * 1024;
    [thread start];
}

char *TVAppleRuntimeRequest(const char *resourcePath, const char *requestJSON) {
    @autoreleasepool {
        if (!resourcePath || !requestJSON) return failure("参数无效：resourcePath 或 requestJSON 为空");
        if (TVAppleRuntimeHasFailed()) return failure("HotSpot 21 JVM 已失败");

        JNIEnv *env = NULL;
        pthread_mutex_lock(&startLock);
        char *startError = ensureRuntimeLocked(resourcePath, &env);
        pthread_mutex_unlock(&startLock);
        if (startError) return startError;

        if (!env && (*runtimeVM)->AttachCurrentThread(runtimeVM, (void **)&env, NULL) != JNI_OK) {
            return failure("无法将工作线程附加到 HotSpot JVM");
        }
        if ((*env)->ExceptionCheck(env) || !requestMethod) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
            pthread_mutex_lock(&stateLock);
            failed = YES;
            pthread_mutex_unlock(&stateLock);
            return failure("HotSpot JVM 异常");
        }
        char *result = performRequest(env, requestJSON);
        (*runtimeVM)->DetachCurrentThread(runtimeVM);
        return result;
    }
}
