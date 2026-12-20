// Data lake + Event Grid + queue + Function, joined by managed identities. No keys or secrets anywhere.
targetScope = 'resourceGroup'

@description('Azure region for all resources. It must offer the Functions Flex Consumption plan.')
param location string = resourceGroup().location

@description('Short prefix used in resource names.')
@minLength(3)
@maxLength(10)
param prefix string = 'filecheck'

var suffix = take(uniqueString(resourceGroup().id), 8)
var queueName = 'new-files'
var landingPrefix = '/blobServices/default/containers/landing/'

func role(id string) string => subscriptionResourceId('Microsoft.Authorization/roleDefinitions', id)
var blobOwner = role('b7e6dc6d-f1e8-4753-8033-0f276bb0955b')
var blobContributor = role('ba92f5b4-2d11-453d-a403-e96b0029c9fe')
var queueContributor = role('974c5e8b-45b9-4653-ba55-5f855dd0fb88')
var queueSender = role('c6a89b2d-59bc-44d0-9896-0f6e12d7b80a')
var tableContributor = role('0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3')
var metricsPublisher = role('3913510d-42f4-4e42-8a64-420c390055eb')

var storageSettings = {
  allowSharedKeyAccess: false
  allowBlobPublicAccess: false
  minimumTlsVersion: 'TLS1_2'
  supportsHttpsTrafficOnly: true
}

// ---- The lake: where files arrive and where they go ----
resource lake 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: toLower('${prefix}lake${suffix}')
  location: location
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: union(storageSettings, { isHnsEnabled: true }) // real folders, and a move is one step
}

resource lakeBlob 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: lake
  name: 'default'
}

resource lakeContainers 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = [for c in ['landing', 'validated', 'quarantine', 'reports']: {
  parent: lakeBlob
  name: c
}]

// ---- A second account for the function's own files and the queue ----
resource host 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: toLower('${prefix}host${suffix}')
  location: location
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: storageSettings
}

resource hostBlob 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: host
  name: 'default'
}

resource codeContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: hostBlob
  name: 'code'
}

resource deadLetter 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: hostBlob
  name: 'undelivered-events'
}

resource hostQueue 'Microsoft.Storage/storageAccounts/queueServices@2023-05-01' = {
  parent: host
  name: 'default'
}

resource queue 'Microsoft.Storage/storageAccounts/queueServices/queues@2023-05-01' = {
  parent: hostQueue
  name: queueName
}

// ---- The function ----
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${prefix}-${suffix}'
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
    workspaceCapping: { dailyQuotaGb: 1 }
  }
}

resource insights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${prefix}-${suffix}'
  location: location
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logs.id
    DisableLocalAuth: true
  }
}

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: 'plan-${prefix}-${suffix}'
  location: location
  kind: 'functionapp'
  sku: { tier: 'FlexConsumption', name: 'FC1' }
  properties: { reserved: true }
}

resource app 'Microsoft.Web/sites@2024-04-01' = {
  name: 'func-${prefix}-${suffix}'
  location: location
  kind: 'functionapp,linux'
  identity: { type: 'SystemAssigned' }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    functionAppConfig: {
      deployment: {
        storage: {
          type: 'blobContainer'
          value: '${host.properties.primaryEndpoints.blob}${codeContainer.name}'
          authentication: { type: 'SystemAssignedIdentity' }
        }
      }
      scaleAndConcurrency: { maximumInstanceCount: 40, instanceMemoryMB: 512 }
      runtime: { name: 'python', version: '3.12' }
    }
    siteConfig: {
      minTlsVersion: '1.2'
      appSettings: [
        { name: 'AzureWebJobsStorage__blobServiceUri', value: host.properties.primaryEndpoints.blob }
        { name: 'AzureWebJobsStorage__queueServiceUri', value: host.properties.primaryEndpoints.queue }
        { name: 'AzureWebJobsStorage__tableServiceUri', value: host.properties.primaryEndpoints.table }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: insights.properties.ConnectionString }
        { name: 'APPLICATIONINSIGHTS_AUTHENTICATION_STRING', value: 'Authorization=AAD' }
        { name: 'QUEUE_NAME', value: queue.name }
        { name: 'LAKE_URL', value: lake.properties.primaryEndpoints.dfs }
      ]
    }
  }
}

resource appHostRoles 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for r in [blobOwner, queueContributor, tableContributor]: {
  scope: host
  name: guid(host.id, app.id, r)
  properties: { roleDefinitionId: r, principalId: app.identity.principalId, principalType: 'ServicePrincipal' }
}]

resource appLakeRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: lake
  name: guid(lake.id, app.id, blobContributor)
  properties: { roleDefinitionId: blobContributor, principalId: app.identity.principalId, principalType: 'ServicePrincipal' }
}

resource appLogRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: insights
  name: guid(insights.id, app.id, metricsPublisher)
  properties: { roleDefinitionId: metricsPublisher, principalId: app.identity.principalId, principalType: 'ServicePrincipal' }
}

// ---- Event Grid: new file in landing -> message in the queue ----
resource topic 'Microsoft.EventGrid/systemTopics@2022-06-15' = {
  name: 'evgt-${prefix}-${suffix}'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: { source: lake.id, topicType: 'Microsoft.Storage.StorageAccounts' }
}

// Both roles are on the whole account. With the roles on just the queue and the container,
// Event Grid refused the subscription ("Managed Identity Authorization Error").
resource topicQueueRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: host
  name: guid(host.id, topic.id, queueSender)
  properties: { roleDefinitionId: queueSender, principalId: topic.identity.principalId, principalType: 'ServicePrincipal' }
}

resource topicDeadLetterRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: host
  name: guid(host.id, topic.id, blobContributor)
  properties: { roleDefinitionId: blobContributor, principalId: topic.identity.principalId, principalType: 'ServicePrincipal' }
}

resource subscription 'Microsoft.EventGrid/systemTopics/eventSubscriptions@2022-06-15' = {
  parent: topic
  name: 'new-file-to-queue'
  properties: {
    eventDeliverySchema: 'CloudEventSchemaV1_0'
    deliveryWithResourceIdentity: {
      identity: { type: 'SystemAssigned' }
      destination: {
        endpointType: 'StorageQueue'
        properties: { resourceId: host.id, queueName: queue.name }
      }
    }
    deadLetterWithResourceIdentity: {
      identity: { type: 'SystemAssigned' }
      deadLetterDestination: {
        endpointType: 'StorageBlob'
        properties: { resourceId: host.id, blobContainerName: deadLetter.name }
      }
    }
    filter: {
      includedEventTypes: ['Microsoft.Storage.BlobCreated']
      subjectBeginsWith: landingPrefix
      // Only calls that FINISH a file. Data Lake clients also send CreateFile first, when the file is still empty.
      advancedFilters: [
        { operatorType: 'StringIn', key: 'data.api', values: ['PutBlob', 'PutBlockList', 'CopyBlob', 'FlushWithClose'] }
      ]
    }
  }
  dependsOn: [topicQueueRole, topicDeadLetterRole]
}

// ---- The person deploying: upload test files, read results, look at the queues ----
resource myLakeRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: lake
  name: guid(lake.id, deployer().objectId, blobContributor)
  properties: { roleDefinitionId: blobContributor, principalId: deployer().objectId }
}

resource myQueueRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: host
  name: guid(host.id, deployer().objectId, queueContributor)
  properties: { roleDefinitionId: queueContributor, principalId: deployer().objectId }
}

output lakeName string = lake.name
output hostName string = host.name
output queueName string = queue.name
output appName string = app.name
