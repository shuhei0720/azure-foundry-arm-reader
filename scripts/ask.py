"""作成したエージェントに質問する。

使い方:
  python scripts/ask.py "コスト関連の Advisor 推奨事項を優先度順にまとめて"

エンドポイントとエージェント名は、setup.sh が書き出す arm-reader.env から読む。
--endpoint と --agent-name で上書きできる。
"""

import argparse
import sys
from pathlib import Path

from azure.ai.projects import AIProjectClient
from azure.identity import DefaultAzureCredential
from openai import APIStatusError

ENV_FILE = Path(__file__).resolve().parent.parent / "arm-reader.env"


def load_env() -> dict[str, str]:
    values: dict[str, str] = {}
    if ENV_FILE.exists():
        for line in ENV_FILE.read_text(encoding="utf-8").splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                key, value = line.split("=", 1)
                values[key.strip()] = value.strip().strip('"')
    return values


def main() -> int:
    env = load_env()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("question", help="エージェントへの質問")
    parser.add_argument("--endpoint", default=env.get("PROJECT_ENDPOINT"))
    parser.add_argument("--agent-name", default=env.get("AGENT_NAME"))
    args = parser.parse_args()

    if not args.endpoint or not args.agent_name:
        print("エンドポイントとエージェント名がわかりません。setup.sh を先に実行するか、--endpoint と --agent-name を指定してください。", file=sys.stderr)
        return 1

    credential = DefaultAzureCredential(exclude_interactive_browser_credential=True)
    with AIProjectClient(endpoint=args.endpoint, credential=credential) as project:
        with project.get_openai_client(agent_name=args.agent_name) as client:
            try:
                response = client.responses.create(input=args.question)
            except APIStatusError as err:
                # エラーの本文をそのまま出す（ツール呼び出しの失敗理由が入っていることがある）
                print(f"エラー {err.status_code}: {err.message}", file=sys.stderr)
                print(err.response.text, file=sys.stderr)
                return 1
            print(response.output_text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
