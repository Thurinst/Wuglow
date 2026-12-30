#!/usr/bin/env python3
"""Wuglow 本地 MCP 服务（stdio，只读）：供本机 Agent 查询翻译记忆。
不联网、不写数据。用法：python3 tools/wuglow-mcp.py
MCP 客户端配置 command=python3 args=[本文件绝对路径]。"""
import json, os, sqlite3, sys
BASE = os.path.expanduser("~/Library/Application Support/无感翻译")
TOOLS = [
 {"name":"read_memory_md","description":"读取 MEMORY.md/STYLE.md/PROFILE.md 真实内容",
  "inputSchema":{"type":"object","properties":{"file":{"type":"string","enum":["MEMORY.md","STYLE.md","PROFILE.md"]},"required":["file"]}}},
 {"name":"search_terms","description":"按关键词搜索记忆词条（只读）",
  "inputSchema":{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}},
 {"name":"memory_stats","description":"记忆词条/事件计数（只读）",
  "inputSchema":{"type":"object","properties":{}}},
]
def call(name, args):
    if name == "read_memory_md":
        p = os.path.join(BASE, "TranslationMemory", args.get("file","MEMORY.md"))
        return open(p, encoding="utf-8").read() if os.path.exists(p) else "文件不存在（先在 App 记忆页导出 .md）"
    db = os.path.join(BASE, "TranslationMemory", "memory.db")
    if not os.path.exists(db): return "memory.db 不存在"
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    try:
        if name == "search_terms":
            rows = con.execute("SELECT lemma FROM lexemes WHERE lemma LIKE ? LIMIT 20",
                               (f"%{args.get('query','')}%",)).fetchall()
            return json.dumps(rows, ensure_ascii=False)
        if name == "memory_stats":
            t = con.execute("SELECT COUNT(*) FROM lexemes").fetchone()[0]
            return json.dumps({"terms": t}, ensure_ascii=False)
    except Exception as e:
        return f"查询失败: {e}"
    finally:
        con.close()
    return "unknown tool"
for line in sys.stdin:
    try: req = json.loads(line)
    except Exception: continue
    method, rid = req.get("method"), req.get("id")
    if method == "initialize":
        result = {"protocolVersion":"2024-11-05","capabilities":{"tools":{}},
                  "serverInfo":{"name":"wuglow","version":"1.0"}}
    elif method == "tools/list":
        result = {"tools": TOOLS}
    elif method == "tools/call":
        p = req.get("params", {})
        result = {"content":[{"type":"text","text":call(p.get("name",""), p.get("arguments",{}))}]}
    elif rid is None:
        continue
    else:
        result = {}
    print(json.dumps({"jsonrpc":"2.0","id":rid,"result":result}, ensure_ascii=False), flush=True)
