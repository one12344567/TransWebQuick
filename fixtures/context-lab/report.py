"""Verify recorded snapshots and regenerate the offline replay without any network access."""
import json, pathlib, statistics, sys
base=pathlib.Path(__file__).resolve().parent
def load(file):
    rows=[json.loads(x) for x in pathlib.Path(file).read_text().splitlines()]
    assert rows[0].get("model") and rows[9].get("checks")=="passed"
    trials={r["id"]:r for r in rows[10:]}
    assert len(trials)==16==len(rows[10:])
    for r in trials.values():
        assert set(r["input"])=={"before","after","selectedText","sceneLabels"}
        assert r["answer"]==r["frames"][-1][1] and 0<=r["frames"][0][0]<=r["totalMS"]
    print(file, "input / output tokens",*[sum(t[k] for t in trials.values()) for k in ["inputTokens","outputTokens"]],
          "median first / total ms",statistics.median(t["frames"][0][0] for t in trials.values()), statistics.median(t["totalMS"] for t in trials.values()))
    print("photo label token deltas", [t["inputTokens"]-trials["blind-"+t["input"]["selectedText"]]["inputTokens"] for t in list(trials.values())[:9] if t["input"]["sceneLabels"]])
    checks={"bank-credit":["银行"],"bank-river":["岸"],"operator":["采样"],"layout":["示例"],"motorcycle_left.png":["车牌"],
            "coffee.png":["盘"],"conflict":["舞台"],"phrase":["冻结","检测器"],"paragraph":["不","grid_sample","0.05","\n\n"]}
    for name,parts in checks.items():
        answer=trials[name]["answer"]
        if not all(part in answer for part in parts) or (name=="conflict" and answer!="舞台"):
            print("REVIEW",name,answer)
    return trials
if len(sys.argv)>1:
    load(sys.argv[1])
else:
    runs=[load(base/"baseline"/(name+".jsonl")) for name in ["v1","v2"]]
    assert runs[0].keys()==runs[1].keys()
    for k in runs[0]:
        assert runs[0][k]["input"]==runs[1][k]["input"]
    (base/"replay.js").write_text("const runs = "+json.dumps(runs,ensure_ascii=False)+";\n")
