# 影核 PythonHost 测试源：通过公共 CMS 接口演示 search/detail/play。
from base.spider import Spider
import requests


class Spider(Spider):
    BASE = "https://api.xinlangapi.com/xinlangapi.php/provide/vod/"

    def init(self, extend=""):
        pass

    def _get(self, params):
        params.setdefault("ac", "videolist")
        params.setdefault("pg", "1")
        r = requests.get(self.BASE, params=params, timeout=15, verify=False)
        r.raise_for_status()
        return r.json()

    def homeContent(self, filter):
        d = self._get({})
        return {
            "class": [
                {"type_id": "1", "type_name": "最新"},
                {"type_id": "2", "type_name": "动作片"},
            ],
            "list": d.get("list", [])[:20],
        }

    def homeVideoContent(self):
        return {"list": self._get({}).get("list", [])[:20]}

    def categoryContent(self, tid, pg, filter, extend):
        d = self._get({"pg": pg})
        return {
            "list": d.get("list", []),
            "page": int(d.get("page", pg) or 1),
            "pagecount": int(d.get("pagecount", 1) or 1),
            "limit": "20",
            "total": int(d.get("total", 0) or 0),
        }

    def searchContent(self, key, quick, pg="1"):
        d = self._get({"wd": key, "pg": pg})
        return {"list": d.get("list", []), "page": int(d.get("page", pg) or 1)}

    def detailContent(self, ids):
        vid = ids[0] if isinstance(ids, list) else str(ids)
        d = self._get({"ac": "detail", "ids": vid})
        return {"list": d.get("list", [])}

    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": id, "header": {}}
