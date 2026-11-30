// ============================================================================
// Module: playbooks/nsg-role.bicep
// Purpose: Grants the PB04 Block-IP playbook identity Network Contributor on
// ONE NSG - the narrowest scope that lets it maintain its deny rule. Invoked
// with scope: resourceGroup(<NSG resource group>) from main.bicep.
// ============================================================================

@description('Name of the existing NSG holding the Sentinel block list.')
param nsgName string

@description('Object ID of the playbook managed identity.')
param principalId string

var networkContributorRoleId = '4d97b98b-1d4f-4787-a291-c67834d212e7'

resource nsg 'Microsoft.Network/networkSecurityGroups@2023-09-01' existing = {
  name: nsgName
}

resource nsgRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(nsg.id, principalId, networkContributorRoleId)
  scope: nsg
  properties: {
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', networkContributorRoleId)
    description: 'PB04 Block-IP playbook: maintain the Sentinel-Block-List deny rule on this NSG only.'
  }
}
