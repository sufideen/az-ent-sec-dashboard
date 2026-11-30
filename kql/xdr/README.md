# Defender XDR hunting queries

Run these in **Defender portal → Investigation & response → Hunting → Advanced hunting**
once Microsoft Sentinel is connected to the Defender portal and Defender XDR
licences (M365 E5 / Defender trial) are active. They use the XDR tables
(`DeviceProcessEvents`, `CloudAppEvents`, `AlertInfo`, `AlertEvidence`), which
are not available in a Sentinel-only workspace.

| File | Hunts for | MITRE |
|---|---|---|
| `encoded-powershell.kql` | Base64-encoded PowerShell on endpoints | T1059.001, T1027 |
| `mailbox-forwarding-rule.kql` | Inbox rules forwarding mail externally (BEC persistence) | T1114.003 |
| `user-alerts-across-products.kql` | One user in alerts from 2+ Defender products in 24h | correlation |

**Promotion path:** a hunt that keeps finding real activity becomes a custom
detection rule (Defender portal) or a Sentinel analytics rule in
`bicep/main.bicep`, reviewed through a pull request like every other detection.
