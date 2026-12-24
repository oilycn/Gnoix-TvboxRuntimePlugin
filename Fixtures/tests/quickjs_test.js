// 影核 QuickJS 测试源：仅使用 TVBox JS 环境的标准 req / URLSearchParams。
const BASE = 'https://api.xinlangapi.com/xinlangapi.php/provide/vod/';

function api(params) {
    const q = new URLSearchParams(params).toString();
    const res = req(BASE + '?' + q, { timeout: 15000 });
    if (res.code >= 400) throw new Error('CMS HTTP ' + res.code);
    return JSON.parse(res.content);
}

export default {
    async init() {},
    async home() {
        const d = api({ ac: 'videolist', pg: '1' });
        return {
            class: [
                { type_id: '1', type_name: '最新' },
                { type_id: '2', type_name: '动作片' },
            ],
            list: (d.list || []).slice(0, 20),
        };
    },
    async category(tid, pg) {
        const d = api({ ac: 'videolist', pg: String(pg || 1) });
        return {
            list: d.list || [],
            page: Number(d.page || pg || 1),
            pagecount: Number(d.pagecount || 1),
            limit: '20',
            total: Number(d.total || 0),
        };
    },
    async search(wd, quick, pg) {
        const d = api({ ac: 'videolist', wd: wd, pg: String(pg || 1) });
        return { list: d.list || [], page: Number(d.page || pg || 1) };
    },
    async detail(ids) {
        const id = Array.isArray(ids) ? ids[0] : String(ids);
        const d = api({ ac: 'detail', ids: id });
        return { list: d.list || [] };
    },
    async play(flag, id) {
        return { parse: 0, url: id, header: {} };
    },
};
