// ============================================================================
// Playbook 02 - Enrich incident with sign-in context  (enrichment)
//
// Trigger : Microsoft Sentinel incident created (run by automation rule)
// Does    : For every Account entity -> 7 days of SigninLogs for that user:
//              sign-ins, failures, countries, distinct IPs, apps
//           For every IP entity      -> 7 days of SigninLogs from that IP:
//              sign-ins, failures, distinct users (and who), countries
//           Each result is written to the incident as a comment, so the
//           analyst opens an incident that already answers "is this normal
//           for this user / this IP?" - the first 5-10 minutes of triage.
// How     : Log Analytics Query API, authenticated with the playbook's
//           managed identity. No third-party enrichment service, no API key.
// RBAC    : Log Analytics Reader + Microsoft Sentinel Responder (workspace)
//
// Entity values come from our own analytics rules, but they are still
// treated as untrusted input: double quotes are stripped before they are
// placed inside the KQL string literal, so a crafted value cannot break out
// of the "..." and inject extra query operators.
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

@description('Workspace ID (customerId GUID) of the Sentinel Log Analytics workspace.')
param workspaceCustomerId string

@description('How far back the enrichment looks.')
param lookback string = '7d'

var connectionRef = '@parameters(\'$connections\')[\'azuresentinel\'][\'connectionId\']'
var relatedEntities = '@triggerBody()?[\'object\']?[\'properties\']?[\'relatedEntities\']'
// Log Analytics Query API (data plane). Fixed public-cloud audience/host.
#disable-next-line no-hardcoded-env-urls
var laQueryUri = 'https://api.loganalytics.io/v1/workspaces/${workspaceCustomerId}/query'
#disable-next-line no-hardcoded-env-urls
var laAudience = 'https://api.loganalytics.io'

// Row/column helpers for the comment text
var accountRow = 'body(\'Query_account_signins\')?[\'tables\']?[0]?[\'rows\']?[0]'
var ipRow = 'body(\'Query_ip_signins\')?[\'tables\']?[0]?[\'rows\']?[0]'

resource playbook 'Microsoft.Logic/workflows@2019-05-01' = {
  name: playbookName
  location: location
  tags: union(tags, {
    'hidden-SentinelTemplateName': 'SecOpsPlatform-Enrich-SignInContext'
    playbookPurpose: 'enrichment'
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
        'Entities_-_Get_Accounts': {
          type: 'ApiConnection'
          inputs: {
            host: {
              connection: {
                name: connectionRef
              }
            }
            method: 'post'
            path: '/entities/account'
            body: relatedEntities
          }
          runAfter: {}
        }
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
            body: relatedEntities
          }
          runAfter: {}
        }
        For_each_account: {
          type: 'Foreach'
          foreach: '@body(\'Entities_-_Get_Accounts\')?[\'Accounts\']'
          // One account at a time: parallel comment writes to the same incident
          // can be rejected by Sentinel (first live run: account comment failed
          // while the IP comment, written the same second, succeeded).
          runtimeConfiguration: {
            concurrency: {
              repetitions: 1
            }
          }
          runAfter: {
            'Entities_-_Get_Accounts': [
              'Succeeded'
            ]
          }
          actions: {
            Compose_UPN: {
              type: 'Compose'
              // Name + UPNSuffix when the rule mapped a UPN; Name alone otherwise
              inputs: '@{if(empty(items(\'For_each_account\')?[\'UPNSuffix\']), items(\'For_each_account\')?[\'Name\'], concat(items(\'For_each_account\')?[\'Name\'], \'@\', items(\'For_each_account\')?[\'UPNSuffix\']))}'
              runAfter: {}
            }
            Query_account_signins: {
              type: 'Http'
              inputs: {
                method: 'POST'
                uri: laQueryUri
                authentication: {
                  type: 'ManagedServiceIdentity'
                  audience: laAudience
                }
                body: {
                  query: '@{concat(\'SigninLogs | where TimeGenerated > ago(${lookback}) | where UserPrincipalName =~ "\', replace(outputs(\'Compose_UPN\'), \'"\', \'\'), \'" | summarize SignIns = count(), Failures = countif(ResultType != "0"), Countries = strcat_array(make_set(tostring(LocationDetails.countryOrRegion), 10), ", "), DistinctIPs = dcount(IPAddress), Apps = strcat_array(make_set(AppDisplayName, 5), ", ")\')}'
                }
              }
              runAfter: {
                Compose_UPN: [
                  'Succeeded'
                ]
              }
            }
            Comment_account_context: {
              type: 'ApiConnection'
              inputs: {
                host: {
                  connection: {
                    name: connectionRef
                  }
                }
                method: 'post'
                retryPolicy: {
                  type: 'exponential'
                  count: 4
                  interval: 'PT10S'
                }
                path: '/Incidents/Comment'
                body: {
                  incidentArmId: '@triggerBody()?[\'object\']?[\'id\']'
                  message: '<p><b>[PB02 Enrich]</b> ${lookback} sign-in context for <b>@{outputs(\'Compose_UPN\')}</b></p><ul><li>Sign-ins: @{${accountRow}?[0]}</li><li>Failures: @{${accountRow}?[1]}</li><li>Countries: @{${accountRow}?[2]}</li><li>Distinct IPs: @{${accountRow}?[3]}</li><li>Apps: @{${accountRow}?[4]}</li></ul>'
                }
              }
              runAfter: {
                Query_account_signins: [
                  'Succeeded'
                ]
              }
            }
          }
        }
        For_each_ip: {
          type: 'Foreach'
          foreach: '@body(\'Entities_-_Get_IPs\')?[\'IPs\']'
          // Start only after the account loop finishes (success OR failure), so
          // the two loops never write comments to the incident at the same time.
          runAfter: {
            'Entities_-_Get_IPs': [
              'Succeeded'
            ]
            For_each_account: [
              'Succeeded'
              'Failed'
              'TimedOut'
            ]
          }
          runtimeConfiguration: {
            concurrency: {
              repetitions: 1
            }
          }
          actions: {
            Query_ip_signins: {
              type: 'Http'
              inputs: {
                method: 'POST'
                uri: laQueryUri
                authentication: {
                  type: 'ManagedServiceIdentity'
                  audience: laAudience
                }
                body: {
                  query: '@{concat(\'SigninLogs | where TimeGenerated > ago(${lookback}) | where IPAddress == "\', replace(items(\'For_each_ip\')?[\'Address\'], \'"\', \'\'), \'" | summarize SignIns = count(), Failures = countif(ResultType != "0"), DistinctUsers = dcount(UserPrincipalName), Users = strcat_array(make_set(UserPrincipalName, 5), ", "), Countries = strcat_array(make_set(tostring(LocationDetails.countryOrRegion), 5), ", ")\')}'
                }
              }
              runAfter: {}
            }
            Comment_ip_context: {
              type: 'ApiConnection'
              inputs: {
                host: {
                  connection: {
                    name: connectionRef
                  }
                }
                method: 'post'
                retryPolicy: {
                  type: 'exponential'
                  count: 4
                  interval: 'PT10S'
                }
                path: '/Incidents/Comment'
                body: {
                  incidentArmId: '@triggerBody()?[\'object\']?[\'id\']'
                  message: '<p><b>[PB02 Enrich]</b> ${lookback} sign-in context for IP <b>@{items(\'For_each_ip\')?[\'Address\']}</b></p><ul><li>Sign-ins: @{${ipRow}?[0]}</li><li>Failures: @{${ipRow}?[1]}</li><li>Distinct users: @{${ipRow}?[2]} (@{${ipRow}?[3]})</li><li>Countries: @{${ipRow}?[4]}</li></ul><p>Many users from one IP with a high failure count suggests password spraying.</p>'
                }
              }
              runAfter: {
                Query_ip_signins: [
                  'Succeeded'
                ]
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
