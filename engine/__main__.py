"""python -m engine inspect|analyze"""
import argparse
import json
import sys

from . import __version__
from .run import read_plan, run


def main(argv=None):
    parser = argparse.ArgumentParser(description="CytoRhytm 离线 FCS 分析内核")
    parser.add_argument("--version", action="version", version=__version__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name, description in (("inspect", "读取并检查面板"), ("analyze", "应用分析方案并导出结果")):
        cmd = commands.add_parser(name, help=description)
        cmd.add_argument("files", nargs="+", metavar="FCS")
        cmd.add_argument("--out", required=name == "analyze", help="新结果目录，不覆盖旧结果")
        if name == "analyze":
            cmd.add_argument("--plan", required=True, help="分析方案 JSON")
    args = parser.parse_args(argv)
    try:
        plan = read_plan(args.plan) if args.command == "analyze" else None
        manifest = run(args.files, output=args.out, plan=plan)
    except (ValueError, OSError) as exc:
        print(f"分析未完成：{exc}", file=sys.stderr)
        return 2
    if args.out is None:
        print(json.dumps(manifest, ensure_ascii=False, indent=2, allow_nan=False))
    else:
        for s in manifest["samples"]:
            print(f"{s['sample_id']}  {s['file']}  {s['event_count']:,} 事件  {len(s['channels'])} 通道")
        print(f"已写入 {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
