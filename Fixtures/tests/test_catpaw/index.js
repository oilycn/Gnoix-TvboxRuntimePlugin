// 影核 NodeHost / CatPawOpen 测试 bundle：无外部依赖，使用 nodejs-mobile 内置 fetch。
const BASE = 'https://api.xinlangapi.com/xinlangapi.php/provide/vod/';

async function api(params) {
    const q = new URLSearchParams({ ac: 'videolist', pg: '1', ...params }).toString();
    const res = await fetch(BASE + '?' + q, { headers: { 'User-Agent': 'okhttp/4.12.0' } });
    if (!res.ok) throw new Error('CMS HTTP ' + res.status);
    return res.json();
}

exports.start = async function start(config) {
    const server = catServerFactory(async (req, res) => {
        const url = new URL(req.url, 'http://127.0.0.1');
        const send = (obj) => {
            res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
            res.end(JSON.stringify(obj));
        };
        if (req.method === 'GET' && url.pathname === '/config') {
            return send({
                video: {
                    sites: [{ key: 'test_catpaw', name: '测试猫源', type: 3, api: '/spider/test_catpaw/3', searchable: 1 }],
                },
            });
        }
        if (req.method !== 'POST' || !url.pathname.startsWith('/spider/test_catpaw/3/')) {
            res.writeHead(404);
            return res.end('not found');
        }
        let body = {};
        const chunks = [];
        for await (const chunk of req) chunks.push(chunk);
        if (chunks.length) {
            try { body = JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch {}
        }
        const route = url.pathname.split('/').pop();
        try {
            if (route === 'init') return send({});
            if (route === 'home') {
                const d = await api({});
                return send({
                    class: [
                        { type_id: '1', type_name: '最新' },
                        { type_id: '2', type_name: '动作片' },
                    ],
                    list: (d.list || []).slice(0, 20),
                });
            }
            if (route === 'category') {
                const d = await api({ pg: String(body.page || 1) });
                return send({
                    list: d.list || [],
                    page: Number(d.page || body.page || 1),
                    pagecount: Number(d.pagecount || 1),
                    limit: '20',
                    total: Number(d.total || 0),
                });
            }
            if (route === 'search') {
                const d = await api({ wd: body.wd || '', pg: String(body.page || 1) });
                return send({ list: d.list || [], page: Number(d.page || body.page || 1) });
            }
            if (route === 'detail') {
                const d = await api({ ac: 'detail', ids: String(body.id || '') });
                return send({ list: d.list || [] });
            }
            if (route === 'play') {
                return send({ parse: 0, url: body.id || '', header: {} });
            }
            res.writeHead(404);
            return res.end(JSON.stringify({ error: 'unknown route' }));
        } catch (error) {
            res.writeHead(500, { 'content-type': 'application/json' });
            res.end(JSON.stringify({ error: String(error && error.message || error) }));
        }
    });
    server.listen(0, '127.0.0.1');
};
