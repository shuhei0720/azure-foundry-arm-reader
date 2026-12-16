// Foundry リソース・プロジェクト・モデルデプロイと、データプレーン用のロール割り当てを作る。
// テナントルート管理グループへの Reader 付与と OpenAPI 接続の作成は scripts/setup.sh が行う。

@description('Foundry リソース名（カスタムサブドメインにも使うため、全世界で一意）')
@minLength(2)
@maxLength(64)
param accountName string

@description('Foundry プロジェクト名')
param projectName string = 'arm-reader'

@description('リージョン')
param location string = resourceGroup().location

@description('デプロイするモデル名（デプロイ名にも使う）')
param modelName string = 'gpt-6.1-terra'

@description('モデルのバージョン')
param modelVersion string = '2026-10-26'

@description('デプロイの種類')
@allowed([
  'GlobalStandard'
  'DataZoneStandard'
])
param deploymentSku string = 'GlobalStandard'

@description('容量（1 = 1,000 TPM）')
@minValue(1)
param capacity int = 500

@description('Foundry User ロールの定義 ID（setup.sh が名前から引いて渡す）')
param foundryUserRoleId string

@description('スクリプトを実行するユーザーまたはサービスプリンシパルのオブジェクト ID。空なら割り当てない')
param deployerPrincipalId string = ''

@allowed([
  'User'
  'ServicePrincipal'
])
param deployerPrincipalType string = 'User'

resource account 'Microsoft.CognitiveServices/accounts@2025-06-01' = {
  name: accountName
  location: location
  kind: 'AIServices'
  sku: {
    name: 'S0'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    allowProjectManagement: true
    customSubDomainName: accountName
    publicNetworkAccess: 'Enabled'
    // キー認証を無効にし、Entra ID だけで使う
    disableLocalAuth: true
  }
}

resource project 'Microsoft.CognitiveServices/accounts/projects@2025-06-01' = {
  parent: account
  name: projectName
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    displayName: projectName
    description: 'Azure テナントを閲覧権限で読み取るエージェント'
  }
}

resource modelDeployment 'Microsoft.CognitiveServices/accounts/deployments@2025-06-01' = {
  parent: account
  name: modelName
  // 同じアカウントへの並列操作を避けるため、プロジェクトの後に作る
  dependsOn: [
    project
  ]
  sku: {
    name: deploymentSku
    capacity: capacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: modelName
      version: modelVersion
    }
  }
}

// 実行者がエージェントを作成・呼び出しできるようにする
resource deployerFoundryUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(deployerPrincipalId)) {
  name: guid(account.id, deployerPrincipalId, foundryUserRoleId)
  scope: account
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', foundryUserRoleId)
    principalId: deployerPrincipalId
    principalType: deployerPrincipalType
  }
}

// プロジェクトのマネージド ID にも Foundry User を付ける（Microsoft の推奨構成）
resource projectFoundryUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account.id, project.id, foundryUserRoleId)
  scope: account
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', foundryUserRoleId)
    principalId: project.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

output accountName string = account.name
output projectId string = project.id
output projectPrincipalId string = project.identity.principalId
output projectEndpoint string = 'https://${accountName}.services.ai.azure.com/api/projects/${projectName}'
output deploymentName string = modelDeployment.name
