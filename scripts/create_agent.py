"""Foundry プロジェクトに、ARM 読み取り用の OpenAPI ツールを持つエージェントを作る（または新しいバージョンを作る）。"""

import argparse
import json
import sys
import time
from pathlib import Path

from azure.ai.projects import AIProjectClient
from azure.ai.projects.models import (
    OpenApiFunctionDefinition,
    OpenApiProjectConnectionAuthDetails,
    OpenApiProjectConnectionSecurityScheme,
    OpenApiTool,
    PromptAgentDefinition,
)
from azure.core.exceptions import HttpResponseError
from azure.identity import DefaultAzureCredential

TOOL_DESCRIPTION = (
    "Read-only access to the whole Azure tenant through Azure Resource Manager: "
    "Resource Graph (resources, management groups, policies, Advisor) and any ARM REST API "
    "(costs, metrics, policy states, role assignments)."
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--endpoint", required=True, help="プロジェクトのエンドポイント")
    parser.add_argument("--deployment", required=True, help="モデルのデプロイ名")
    parser.add_argument("--agent-name", required=True)
    parser.add_argument("--connection-id", required=True, help="OpenAPI 接続のリソース ID")
    parser.add_argument("--spec", required=True, type=Path, help="OpenAPI 定義ファイル")
    parser.add_argument("--instructions", required=True, type=Path, help="指示文ファイル")
    parser.add_argument("--management-group-id", required=True, help="指示文に埋め込む管理グループ ID")
    parser.add_argument("--retries", type=int, default=10, help="権限の反映待ちで再試行する回数")
    args = parser.parse_args()

    spec = json.loads(args.spec.read_text(encoding="utf-8"))
    instructions = args.instructions.read_text(encoding="utf-8").replace(
        "{{MANAGEMENT_GROUP_ID}}", args.management_group_id
    )

    tool = OpenApiTool(
        openapi=OpenApiFunctionDefinition(
            name="azure_arm",
            spec=spec,
            description=TOOL_DESCRIPTION,
            auth=OpenApiProjectConnectionAuthDetails(
                security_scheme=OpenApiProjectConnectionSecurityScheme(
                    project_connection_id=args.connection_id
                )
            ),
        )
    )
    definition = PromptAgentDefinition(
        model=args.deployment,
        instructions=instructions,
        tools=[tool],
    )

    credential = DefaultAzureCredential(exclude_interactive_browser_credential=True)
    with AIProjectClient(endpoint=args.endpoint, credential=credential) as project:
        for attempt in range(1, args.retries + 1):
            try:
                agent = project.agents.create_version(
                    agent_name=args.agent_name,
                    definition=definition,
                )
                print(f"エージェントを作成しました: {agent.name}（バージョン {agent.version}）")
                return 0
            except HttpResponseError as err:
                # ロール割り当ての反映（数分かかる）を待つ
                if err.status_code in (401, 403) and attempt < args.retries:
                    print(f"  権限の反映待ち（{attempt}/{args.retries}）: {err.status_code}。30秒後に再試行します")
                    time.sleep(30)
                    continue
                print(f"エージェントの作成に失敗しました: {err}", file=sys.stderr)
                return 1
    return 1


if __name__ == "__main__":
    sys.exit(main())
