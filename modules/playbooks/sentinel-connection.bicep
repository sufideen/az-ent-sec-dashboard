// ============================================================================
// Module: playbooks/sentinel-connection.bicep
// Purpose: The Microsoft Sentinel API connection shared by every incident-
// triggered playbook. It is created with parameterValueType 'Alternative',
// which means "authenticate as the calling Logic App's managed identity":
// no user account is signed into the connection, no secret is stored, and
// each playbook's access is governed purely by the RBAC its own identity holds
// on the workspace (Microsoft Sentinel Responder).
// ============================================================================

@description('Name of the API connection resource.')
param connectionName string

@description('Azure region. Must match the playbooks that use the connection.')
param location string

@description('Tags applied to the resource.')
param tags object = {}

var managedApiId = subscriptionResourceId('Microsoft.Web/locations/managedApis', location, 'azuresentinel')

resource sentinelConnection 'Microsoft.Web/connections@2016-06-01' = {
  name: connectionName
  location: location
  tags: tags
  #disable-next-line BCP187
  kind: 'V1'
  properties: {
    displayName: connectionName
    #disable-next-line BCP037
    parameterValueType: 'Alternative'
    customParameterValues: {}
    api: {
      id: managedApiId
    }
  }
}

@description('Resource ID of the connection.')
output connectionId string = sentinelConnection.id

@description('Name of the connection.')
output connectionName string = sentinelConnection.name

@description('Managed API ID (azuresentinel) for the $connections parameter.')
output managedApiId string = managedApiId
