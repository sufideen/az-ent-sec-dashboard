// ============================================================================
// Playbook 03 - Revoke user sign-in sessions  (identity containment)
//
// Trigger : Microsoft Sentinel incident (run by an analyst from the incident,
//           or by an automation rule for high-confidence detections only)
// Does    : For every Account entity:
//             - skips protected accounts (break-glass / emergency access) and
//               says so on the incident, so containment can never lock the
//               organisation out of its own tenant
//             - calls Microsoft Graph revokeSignInSessions, which invalidates
//               refresh tokens and session cookies: the attacker's stolen
//               session dies, the user signs in again (with MFA) and carries on
//             - comments success OR failure (with the HTTP status) on the
//               incident - a containment step that fails silently is worse
//               than none
// RBAC    : Microsoft Sentinel Responder (workspace)
//           Microsoft Graph application permission User.RevokeSessions.All on
//           the managed identity - granted by scripts/grant-playbook-permissions.ps1
//           (an Entra ID app-role grant, not Azure RBAC, so it is not in Bicep)
//
// Why revoke rather than disable: revoking is reversible-by-default and
// low-impact, so it is safe to automate. Disabling the account is the next
// escalation and stays a human decision.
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

@description('UPNs this playbook must never act on (lower-case), e.g. break-glass accounts.')
param protectedAccounts array = []

var connectionRef = '@parameters(\'$connections\')[\'azuresentinel\'][\'connectionId\']'
var incidentArmId = '@triggerBody()?[\'object\']?[\'id\']'
// Microsoft Graph host/audience. environment().graph returns the retired
// Azure AD Graph endpoint, so the Microsoft Graph constant is used instead.
#disable-next-line no-hardcoded-env-urls
var graphHost = 'https://graph.microsoft.com'

resource playbook 'Microsoft.Logic/workflows@2019-05-01' = {
  name: playbookName
  location: location
  tags: union(tags, {
    'hidden-SentinelTemplateName': 'SecOpsPlatform-Revoke-UserSessions'
    playbookPurpose: 'containment-identity'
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
        protectedAccounts: {
          defaultValue: protectedAccounts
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
            body: '@triggerBody()?[\'object\']?[\'properties\']?[\'relatedEntities\']'
          }
          runAfter: {}
        }
        For_each_account: {
          type: 'Foreach'
          foreach: '@body(\'Entities_-_Get_Accounts\')?[\'Accounts\']'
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
              inputs: '@{toLower(if(empty(items(\'For_each_account\')?[\'UPNSuffix\']), items(\'For_each_account\')?[\'Name\'], concat(items(\'For_each_account\')?[\'Name\'], \'@\', items(\'For_each_account\')?[\'UPNSuffix\'])))}'
              runAfter: {}
            }
            Is_protected_account: {
              type: 'If'
              expression: {
                and: [
                  {
                    contains: [
                      '@parameters(\'protectedAccounts\')'
                      '@outputs(\'Compose_UPN\')'
                    ]
                  }
                ]
              }
              runAfter: {
                Compose_UPN: [
                  'Succeeded'
                ]
              }
              actions: {
                Comment_skipped_protected: {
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
                      incidentArmId: incidentArmId
                      message: '<p><b>[PB03 Revoke]</b> <b>@{outputs(\'Compose_UPN\')}</b> is a protected account. Sessions NOT revoked - escalate to the security lead for a manual decision.</p>'
                    }
                  }
                  runAfter: {}
                }
              }
              else: {
                actions: {
                  Revoke_sign_in_sessions: {
                    type: 'Http'
                    inputs: {
                      method: 'POST'
                      // Prefer the immutable Entra object ID when the entity has one
                      uri: '${graphHost}/v1.0/users/@{encodeUriComponent(coalesce(items(\'For_each_account\')?[\'AadUserId\'], outputs(\'Compose_UPN\')))}/revokeSignInSessions'
                      authentication: {
                        type: 'ManagedServiceIdentity'
                        audience: graphHost
                      }
                    }
                    runAfter: {}
                  }
                  Comment_revoked: {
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
                        incidentArmId: incidentArmId
                        message: '<p><b>[PB03 Revoke]</b> Sign-in sessions revoked for <b>@{outputs(\'Compose_UPN\')}</b> at @{utcNow()} UTC. Refresh tokens are invalid; the user must re-authenticate with MFA. Next step if compromise is confirmed: reset credentials and review MFA methods.</p>'
                      }
                    }
                    runAfter: {
                      Revoke_sign_in_sessions: [
                        'Succeeded'
                      ]
                    }
                  }
                  Comment_revoke_failed: {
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
                        incidentArmId: incidentArmId
                        message: '<p><b>[PB03 Revoke] FAILED</b> for <b>@{outputs(\'Compose_UPN\')}</b> - HTTP @{outputs(\'Revoke_sign_in_sessions\')?[\'statusCode\']}. Containment NOT applied: revoke manually in Entra ID and check the playbook identity has User.RevokeSessions.All.</p>'
                      }
                    }
                    runAfter: {
                      Revoke_sign_in_sessions: [
                        'Failed'
                        'TimedOut'
                      ]
                    }
                  }
                }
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

@description('Object ID of the playbook managed identity (for RBAC and the Graph app-role grant).')
output principalId string = playbook.identity.principalId
