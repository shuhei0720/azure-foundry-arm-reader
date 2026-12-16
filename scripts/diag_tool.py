"""OpenAPI ツールの失敗原因を切り分ける。

最小限の OpenAPI 定義を持つ一時エージェントを作り、同じ接続（マネージド ID）で ARM を呼ばせる。
  A: GET /subscriptions のみ（本文なし・最小構成）
  B: Resource Graph の POST（query だけの本文）
  C: 本番と同じ azure-arm-openapi.json
A が失敗 → 認証（マネージド ID・接続）の問題。A が成功して B/C が失敗 → ツール定義の問題。
一時エージェントは最後に削除する。
"""

import json
import sys
from pathlib import Path

from azure.ai.projects import AIProjectClient
from azure.ai.projects.models import (
    OpenApiFunctionDefinition,
    OpenApiProjectConnectionAuthDetails,
    OpenApiProjectConnectionSecurityScheme,
    OpenApiTool,
    PromptAgentDefinition,
)
from azure.identity import DefaultAzureCredential
from openai import APIStatusError

REPO = Path(__file__).resolve().parent.parent


def load_env() -> dict[str, str]:
    values: dict[str, str] = {}
    for line in (REPO / "arm-reader.env").read_text(encoding="utf-8").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            values[k.strip()] = v.strip().strip('"')
    return values


SPEC_A = {
    "openapi": "3.0.3",
    "info": {"title": "diag-a", "version": "1.0.0"},
    "servers": [{"url": "https://management.azure.com"}],
    "paths": {
        "/subscriptions": {
            "get": {
                "operationId": "listSubscriptions",
                "summary": "List Azure subscriptions",
                "parameters": [
                    {"name": "api-version", "in": "query", "required": True,
                     "schema": {"type": "string", "default": "2022-12-01"}}
                ],
                "responses": {"200": {"description": "OK"}},
            }
        }
    },
}

SPEC_B = {
    "openapi": "3.0.3",
    "info": {"title": "diag-b", "version": "1.0.0"},
    "servers": [{"url": "https://management.azure.com"}],
    "paths": {
        "/providers/Microsoft.ResourceGraph/resources": {
            "post": {
                "operationId": "queryResourceGraph",
                "summary": "Run an Azure Resource Graph KQL query",
                "parameters": [
                    {"name": "api-version", "in": "query", "required": True,
                     "schema": {"type": "string", "default": "2024-04-01"}}
                ],
                "requestBody": {
                    "required": True,
                    "content": {"application/json": {"schema": {
                        "type": "object",
                        "required": ["query"],
                        "properties": {"query": {"type": "string", "description": "KQL query"}},
                    }}},
                },
                "responses": {"200": {"description": "OK"}},
            }
        }
    },
}

SPEC_D1 = {
    "openapi": "3.0.3",
    "info": {"title": "diag-d1 generic GET path", "version": "1.0.0"},
    "servers": [{"url": "https://management.azure.com"}],
    "paths": {
        "/{path}": {
            "get": {
                "operationId": "armGet",
                "summary": "GET any Azure Resource Manager path",
                "parameters": [
                    {"name": "path", "in": "path", "required": True,
                     "description": "ARM path without leading slash, e.g. subscriptions/<id>",
                     "schema": {"type": "string"}, "x-ms-skip-url-encoding": True},
                    {"name": "api-version", "in": "query", "required": True, "schema": {"type": "string"}},
                ],
                "responses": {"200": {"description": "OK"}},
            }
        }
    },
}

SPEC_D2 = {
    "openapi": "3.0.3",
    "info": {"title": "diag-d2 batch without content", "version": "1.0.0"},
    "servers": [{"url": "https://management.azure.com"}],
    "paths": {
        "/batch": {
            "post": {
                "operationId": "callArmApi",
                "summary": "Call ARM GET requests in a batch",
                "parameters": [
                    {"name": "api-version", "in": "query", "required": True,
                     "schema": {"type": "string", "default": "2020-06-01"}}
                ],
                "requestBody": {"required": True, "content": {"application/json": {"schema": {
                    "type": "object", "required": ["requests"],
                    "properties": {"requests": {"type": "array", "items": {
                        "type": "object", "required": ["httpMethod", "url"],
                        "properties": {
                            "httpMethod": {"type": "string", "enum": ["GET"]},
                            "url": {"type": "string", "description": "Relative ARM path including api-version"},
                        }}}}}}}},
                "responses": {"200": {"description": "OK"}},
            }
        }
    },
}

QUESTION = "ツールを使って、サブスクリプションの名前を5件だけ教えて。ツールの結果やエラーはそのまま見せて。"


def run(project: AIProjectClient, label: str, spec: dict, model: str, connection_id: str) -> None:
    name = f"arm-reader-diag-{label.lower()}"
    print(f"\n--- {label}: {spec['info']['title']} ---")
    tool = OpenApiTool(openapi=OpenApiFunctionDefinition(
        name="azure_arm", spec=spec, description="Read Azure Resource Manager.",
        auth=OpenApiProjectConnectionAuthDetails(
            security_scheme=OpenApiProjectConnectionSecurityScheme(project_connection_id=connection_id)),
    ))
    agent = project.agents.create_version(
        agent_name=name,
        definition=PromptAgentDefinition(model=model, instructions="You must use the azure_arm tool.", tools=[tool]),
    )
    try:
        with project.get_openai_client(agent_name=agent.name) as client:
            try:
                r = client.responses.create(input=QUESTION)
                print("成功:")
                print(r.output_text)
            except APIStatusError as err:
                print(f"失敗 {err.status_code}: {err.response.text}")
    finally:
        project.agents.delete_version(agent_name=agent.name, agent_version=agent.version)


OPS_QUESTIONS = [
    ("queryResourceGraph（最小）", "queryResourceGraph だけを使い、本文は query だけにして、サブスクリプション名を5件出して。エラーならエラー内容をそのまま見せて。"),
    ("queryResourceGraph（options 付き）", "queryResourceGraph だけを使い、本文の options に resultFormat=objectArray と $top=5 を入れて、サブスクリプション名を5件出して。エラーならエラー内容をそのまま見せて。"),
    ("armGet（GET）", "armGet だけを使い、path=subscriptions、api-version=2022-12-01 で呼び、サブスクリプション名を5件出して。エラーならエラー内容をそのまま見せて。"),
    ("queryCost", "queryCost を使い、自分のサブスクリプション1つ（queryResourceGraph で1件取る）の今月のコストをリソースグループ別に上位5件出して。エラーならエラー内容をそのまま見せて。"),
    ("summarizePolicyStates", "summarizePolicyStates を使い、サブスクリプション1つ（queryResourceGraph で1件取る）のポリシー非準拠の件数を出して。エラーならエラー内容をそのまま見せて。"),
]


SIZE_QUESTIONS = [
    ("小: callArmApi で単一サブスクリプション", "callArmApi だけを使い、requests に httpMethod=GET、url=/subscriptions/{sub}?api-version=2022-12-01 を1件入れて呼び、displayName を答えて。エラーならエラー内容をそのまま見せて。"),
    ("大: callArmApi で全サブスクリプション", "callArmApi だけを使い、requests に httpMethod=GET、url=/subscriptions?api-version=2022-12-01 を1件入れて呼び、件数だけ答えて。エラーならエラー内容をそのまま見せて。"),
    ("小: queryResourceGraph で project と limit 5", "queryResourceGraph だけを使い、本文は query だけで、query は resourcecontainers | where type == 'microsoft.resources/subscriptions' | project name | limit 5 にして、結果を見せて。"),
    ("大: queryResourceGraph で project なし・limit なし", "queryResourceGraph だけを使い、本文は query だけで、query は resourcecontainers | where type == 'microsoft.resources/subscriptions' にして（project も limit も付けない）、件数だけ答えて。"),
]


def ops(endpoint: str, agent_name: str, questions=None) -> int:
    """本番エージェントに、操作ごとに質問して、どの呼び方で失敗するかを見る。"""
    credential = DefaultAzureCredential(exclude_interactive_browser_credential=True)
    with AIProjectClient(endpoint=endpoint, credential=credential) as project:
        with project.get_openai_client(agent_name=agent_name) as client:
            for label, question in (questions or OPS_QUESTIONS):
                print(f"\n--- {label} ---")
                try:
                    r = client.responses.create(input=question)
                    print("成功:")
                    print(r.output_text)
                except APIStatusError as err:
                    print(f"失敗 {err.status_code}: {err.response.text}")
    return 0


def main() -> int:
    env = load_env()
    if "--generic" in sys.argv:
        project_name = env["PROJECT_ENDPOINT"].rstrip("/").rsplit("/", 1)[-1]
        conn = (f"/subscriptions/{env['SUBSCRIPTION_ID']}/resourceGroups/{env['RESOURCE_GROUP']}/providers/"
                f"Microsoft.CognitiveServices/accounts/{env['ACCOUNT_NAME']}/projects/{project_name}/connections/azure-arm-readonly")
        global QUESTION
        QUESTION = (f"ツールで subscriptions/{env['SUBSCRIPTION_ID']} を api-version=2022-12-01 で GET し、"
                    "displayName を答えて。エラーならエラー内容をそのまま見せて。")
        credential = DefaultAzureCredential(exclude_interactive_browser_credential=True)
        with AIProjectClient(endpoint=env["PROJECT_ENDPOINT"], credential=credential) as project:
            for label, spec in (("D1", SPEC_D1), ("D2", SPEC_D2)):
                try:
                    run(project, label, spec, "gpt-6.1-terra", conn)
                except Exception as err:  # noqa: BLE001
                    print(f"エージェント作成などで失敗: {err}")
        return 0
    if "--size" in sys.argv:
        qs = [(l, q.replace("{sub}", env["SUBSCRIPTION_ID"])) for l, q in SIZE_QUESTIONS]
        return ops(env["PROJECT_ENDPOINT"], env["AGENT_NAME"], qs)
    if "--ops" in sys.argv:
        return ops(env["PROJECT_ENDPOINT"], env["AGENT_NAME"])
    endpoint = env["PROJECT_ENDPOINT"]
    sub = env["SUBSCRIPTION_ID"]
    rg = env["RESOURCE_GROUP"]
    account = env["ACCOUNT_NAME"]
    project_name = endpoint.rstrip("/").rsplit("/", 1)[-1]
    connection_id = (f"/subscriptions/{sub}/resourceGroups/{rg}/providers/Microsoft.CognitiveServices"
                     f"/accounts/{account}/projects/{project_name}/connections/azure-arm-readonly")
    model = next((a for a in sys.argv[1:] if not a.startswith("--")), "gpt-6.1-terra")
    spec_c = json.loads((REPO / "azure-arm-openapi.json").read_text(encoding="utf-8"))

    credential = DefaultAzureCredential(exclude_interactive_browser_credential=True)
    with AIProjectClient(endpoint=endpoint, credential=credential) as project:
        for label, spec in (("A", SPEC_A), ("B", SPEC_B), ("C", spec_c)):
            try:
                run(project, label, spec, model, connection_id)
            except Exception as err:  # noqa: BLE001 - 切り分けのため何でも表示する
                print(f"エージェント作成などで失敗: {err}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
