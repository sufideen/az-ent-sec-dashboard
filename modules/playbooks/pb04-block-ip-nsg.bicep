// ============================================================================
// Playbook 04 - Block attacker IPs at the network edge  (network containment)
//
// Trigger : Microsoft Sentinel incident (run by an analyst from the incident)
// Does    : 1. Takes the incident's IP entities
//           2. Drops anything that must never be blocked: private/loopback
//              ranges and an explicit allow-list (office egress, partners,
//              monitoring) - blocking your own gateway is a self-inflicted outage
//           3. Reads the current "Sentinel-Block-List" deny rule on the target
//              NSG (or starts an empty list if the rule doesn't exist yet)
//           4. Merges the new IPs with union() - existing blocks are kept,
//              duplicates collapse - and PUTs the rule back
//           5. Comments exactly which IPs were added on the incident
// RBAC    : Network Contributor on the target NSG only (not the subscription)
//           + Microsoft Sentinel Responder (workspace)
//
// Lab vs production: in this lab the block list lives on an NSG. In
// production the same pattern targets an Azure Firewall IP Group or a WAF
// policy custom rule, so the block applies at the edge for every workload,
// and the playbook should be serialised (trigger concurrency = 1) so two
// incidents can't overwrite each other's read-modify-write.
// ============================================================================

@description('Playbook (Logic App) name.')
param playbookName string

@description('Azure region.')
param location string

@description('Tags applied to the resource.')
param tags object = {}

@description('Resource ID of the shared Microsoft Sentinel API connection.')
param sentinelConnectionId string

@description('Managed API ID of the azuresentinel connector.')
param sentinelManagedApiId string

@description('Resource ID of the NSG that holds the Sentinel block list.')
param blockListNsgResourceId string

@description('Name of the deny rule the playbook maintains.')
param blockRuleName string = 'Sentinel-Block-List'

@description('Priority of the deny rule. Must be lower (= evaluated earlier) than any allow rule it should override, and unique in the NSG.')
@minValue(100)
@maxValue(4096)
param blockRulePriority int = 110

@description('Public IPs that must never be blocked (office egress, partners, monitoring).')
param neverBlockIps array = []

var connectionRef = '@parameters(\'$connections\')[\'azuresentinel\'][\'connectionId\']'
var incidentArmId = '@triggerBody()?[\'object\']?[\'id\']'
var armHost = environment().resourceManager // ends with '/'
var ruleUri = '${armHost}${skip(blockListNsgResourceId, 1)}/securityRules/${blockRuleName}?api-version=2023-09-01'

resource playbook 'Microsoft.Logic/workflows@2019-05-01' = {
  name: playbookName
  location: location
  tags: union(tags, {
    'hidden-SentinelTemplateName': 'SecOpsPlatform-Block-IP-NSG'
    playbookPurpose: 'containment-network'
  })
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    state: 'Enabled'
    parameters: {
      '$connections': {
        value: {
          azuresentinel: {
            connectionId: sentinelConnectionId
            connectionName: last(split(sentinelConnectionId, '/'))
            id: sentinelManagedApiId
            connectionProperties: {
              authentication: {
                type: 'ManagedServiceIdentity'
              }
            }
          }
        }
      }
    }
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      parameters: {
        '$connections': {
          defaultValue: {}
          type: 'Object'
        }
        neverBlockIps: {
          defaultValue: neverBlockIps
          type: 'Array'
        }
      }
      triggers: {
        Microsoft_Sentinel_incident: {
          type: 'ApiConnectionWebhook'
          inputs: {
            body: {
              callback_url: '@{listCallbackUrl()}'
            }
            host: {
              connection: {
                name: connectionRef
              }
            }
            path: '/incident-creation'
          }
        }
      }
      actions: {
        'Entities_-_Get_IPs': {
          type: 'ApiConnection'
          inputs: {
            host: {
              connection: {
                name: connectionRef
              }
            }
            method: 'post'
            path: '/entities/ip'
            body: '@triggerBody()?[\'object\']?[\'properties\']?[\'relatedEntities\']'
          }
          runAfter: {}
        }
        Filter_blockable_IPs: {
          type: 'Query'
          inputs: {
            from: '@coalesce(body(\'Entities_-_Get_IPs\')?[\'IPs\'], createArray())'
            // Excludes RFC1918 (10/8, 172.16/12 - approximated as 172.*, which
            // errs on the side of NOT blocking), 192.168/16, loopback, IPv6
            // link-local, and the explicit allow-list.
            where: '@not(or(startsWith(item()?[\'Address\'], \'10.\'), startsWith(item()?[\'Address\'], \'172.\'), startsWith(item()?[\'Address\'], \'192.168.\'), startsWith(item()?[\'Address\'], \'127.\'), startsWith(toLower(item()?[\'Address\']), \'fe80:\'), contains(parameters(\'neverBlockIps\'), item()?[\'Address\'])))'
          }
          runAfter: {
            'Entities_-_Get_IPs': [
              'Succeeded'
            ]
          }
        }
        Select_addresses: {
          type: 'Select'
          inputs: {
            from: '@body(\'Filter_blockable_IPs\')'
            select: '@item()?[\'Address\']'
          }
          runAfter: {
            Filter_blockable_IPs: [
              'Succeeded'
            ]
          }
        }
        Anything_to_block: {
          type: 'If'
          expression: {
            and: [
              {
                greater: [
                  '@length(body(\'Select_addresses\'))'
                  0
                ]
              }
            ]
          }
          runAfter: {
            Select_addresses: [
              'Succeeded'
            ]
          }
          actions: {
            Get_existing_rule: {
              type: 'Http'
              inputs: {
                method: 'GET'
                uri: ruleUri
                authentication: {
                  type: 'ManagedServiceIdentity'
                  audience: armHost
                }
              }
              runAfter: {}
            }
            Compose_existing_list: {
              type: 'Compose'
              // 404 on first run = no rule yet = empty list
              inputs: '@if(equals(outputs(\'Get_existing_rule\')?[\'statusCode\'], 200), coalesce(body(\'Get_existing_rule\')?[\'properties\']?[\'sourceAddressPrefixes\'], createArray()), createArray())'
              runAfter: {
                Get_existing_rule: [
                  'Succeeded'
                  'Failed'
                ]
              }
            }
            Compose_merged_list: {
              type: 'Compose'
              inputs: '@union(outputs(\'Compose_existing_list\'), body(\'Select_addresses\'))'
              runAfter: {
                Compose_existing_list: [
                  'Succeeded'
                ]
              }
            }
            Put_block_rule: {
              type: 'Http'
              inputs: {
                method: 'PUT'
                uri: ruleUri
                authentication: {
                  type: 'ManagedServiceIdentity'
                  audience: armHost
                }
                headers: {
                  'Content-Type': 'application/json'
                }
                body: {
                  properties: {
                    description: 'Managed by Sentinel playbook PB04 - IPs blocked from incidents. Do not edit manually.'
                    priority: blockRulePriority
                    direction: 'Inbound'
                    access: 'Deny'
                    protocol: '*'
                    sourceAddressPrefixes: '@outputs(\'Compose_merged_list\')'
                    sourcePortRange: '*'
                    destinationAddressPrefix: '*'
                    destinationPortRange: '*'
                  }
                }
              }
              runAfter: {
                Compose_merged_list: [
                  'Succeeded'
                ]
              }
            }
            Comment_blocked: {
              type: 'ApiConnection'
              inputs: {
                host: {
                  connection: {
                    name: connectionRef
                  }
                }
                method: 'post'
                path: '/Incidents/Comment'
                body: {
                  incidentArmId: incidentArmId
                  message: '<p><b>[PB04 Block-IP]</b> Added to NSG rule <b>${blockRuleName}</b> at @{utcNow()} UTC: @{join(body(\'Select_addresses\'), \', \')}. Block list now holds @{length(outputs(\'Compose_merged_list\'))} address(es). Remove an entry from the rule to unblock.</p>'
                }
              }
              runAfter: {
                Put_block_rule: [
                  'Succeeded'
                ]
              }
            }
            Comment_block_failed: {
              type: 'ApiConnection'
              inputs: {
                host: {
                  connection: {
                    name: connectionRef
                  }
                }
                method: 'post'
                path: '/Incidents/Comment'
                body: {
                  incidentArmId: incidentArmId
                  message: '<p><b>[PB04 Block-IP] FAILED</b> - HTTP @{outputs(\'Put_block_rule\')?[\'statusCode\']}. IPs NOT blocked: @{join(body(\'Select_addresses\'), \', \')}. Block manually and check the playbook identity has Network Contributor on the NSG.</p>'
                }
              }
              runAfter: {
                Put_block_rule: [
                  'Failed'
                  'TimedOut'
                ]
              }
            }
          }
          else: {
            actions: {
              Comment_nothing_to_block: {
                type: 'ApiConnection'
                inputs: {
                  host: {
                    connection: {
                      name: connectionRef
                    }
                  }
                  method: 'post'
                  path: '/Incidents/Comment'
                  body: {
                    incidentArmId: incidentArmId
                    message: '<p><b>[PB04 Block-IP]</b> No blockable public IPs on this incident (private, allow-listed or none). Nothing changed.</p>'
                  }
                }
                runAfter: {}
              }
            }
          }
        }
      }
      outputs: {}
    }
  }
}

@description('Resource ID of the playbook.')
output playbookId string = playbook.id

@description('Object ID of the playbook managed identity (for RBAC).')
output principalId string = playbook.identity.principalId
