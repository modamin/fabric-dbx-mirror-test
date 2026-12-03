# fabric-dbx-mirror-test

PowerShell automation that builds, validates and tears down an end-to-end test of **Microsoft Fabric Mirrored Azure
Databricks Catalog** in a locked-down network:

- The Databricks workspace is reached privately, through a **Fabric VNet data gateway** and the workspace's
  front-end private endpoint.
- The Unity Catalog data lives in an **ADLS Gen2 account with its firewall on** (default Deny). Fabric reads it through
  **trusted workspace access**: a resource instance rule plus the Fabric workspace identity.

The goal is to prove that each hop works, and that it fails when that hop is broken (negative tests).

## Architecture

```mermaid
flowchart LR
  subgraph FABRIC["Microsoft Fabric (F SKU capacity)"]
    direction TB
    subgraph WS["Workspace ws-mirror-dbx-test<br/>(workspace identity = Contributor)"]
      MIRROR["Mirrored Azure Databricks Catalog"]
      SC["OneLake shortcuts"]
      SQL["SQL analytics endpoint"]
      CDBX["Connection: AzureDatabricksWorkspace<br/>service principal, via VNet gateway"]
      CADLS["Connection: AzureDataLakeStorage<br/>workspace identity, cloud"]
      MIRROR -->|"(1) metadata"| CDBX
      MIRROR --> SC --> SQL
      SC -->|"(2) data"| CADLS
    end
  end

  subgraph VNET["Azure spoke VNet"]
    direction TB
    subgraph GWSN["snet-vnetgw /27<br/>Delegation: Microsoft.PowerPlatform/vnetaccesslinks<br/>NSG: nsg-vnetgw"]
      GW["VNet data gateway"]
    end
    DNS[("Private DNS zone<br/>privatelink.azuredatabricks.net<br/>linked to the VNet")]
    subgraph PESN["snet-pe"]
      PE["Front-end private endpoint<br/>databricks_ui_api"]
    end
    subgraph DBXSN["snet-host / snet-container"]
      COMPUTE["VNet-injected Databricks compute<br/>egress via NAT gateway"]
    end
  end

  DBX["Azure Databricks workspace<br/>Unity Catalog"]
  AC["Databricks access connector"]
  ADLS[("ADLS Gen2<br/>firewall default Deny, bypass None")]

  CDBX --> GW
  GW -. "resolves workspace URL" .-> DNS
  GW -->|"HTTPS 443"| PE --> DBX
  DBX --- COMPUTE
  CADLS -->|"trusted workspace access<br/>resource instance rule: Fabric workspace"| ADLS
  AC -->|"resource instance rule: access connector"| ADLS
  COMPUTE -->|"VNet rules: host/container subnets"| ADLS
  DBX -. "UC storage credential" .-> AC
```

### Hops and what proves each one

| # | Hop | Mechanism | Proved by |
|---|---|---|---|
| 1 | Fabric → gateway | VNet data gateway in a delegated subnet | Phase 50; 90 "Gateway healthy" |
| 2 | Gateway → Databricks | Private DNS zone resolves the workspace URL to the front-end private endpoint | Phase 70 connection test; 90 metadata refresh; **N2** (NSG deny 443 to the private endpoint), **N1** (DNS link removed) |
| 3 | Databricks auth/authz | Service principal; UC grants `USE CATALOG`, `USE SCHEMA`, `EXTERNAL USE SCHEMA`, `SELECT`; metastore external data access | Phase 30; 80 metadata refresh; **N4** (revoke `EXTERNAL USE SCHEMA`) |
| 4 | Fabric → ADLS | Resource instance rule for the Fabric workspace and Storage Blob Data Reader (or ACLs) for the workspace identity | Phase 70 ADLS connection test; 90 SQL endpoint read; **N3** (rule removed) |

The mirror only copies **metadata**. Fabric creates OneLake shortcuts to the Delta files in ADLS and reads the data
directly from storage. That's why the Databricks path (hops 2–3) and the storage path (hop 4) are separate and tested
separately.

### Design choices

- **REST first.** Fabric items, gateways and connections go through the Fabric REST API (`lib/FabricRest.psm1`). The
  module handles retries on 429/5xx with backoff, long-running operations and pagination. Azure resources use Az
  PowerShell; Databricks uses its REST API and the SQL Statement Execution API.
- **Discovery over guessing.** Phase 70 reads `GET /connections/supportedConnectionTypes` to find connection type names,
  creation methods and parameters. They are cached in `state/connection-types.json` and can be overridden in config.
- **Idempotent, state-driven.** Every phase reuses what exists. `state/state.json` records each resource's ID and whether
  this test **created** it, and teardown deletes only those. Shared resources (the VNet, an existing DNS link, the
  storage account) are never modified beyond the additions listed here.
- **Connections created before the mirror**, with the connection test **on**. Creating a connection then proves its
  network path, and the mirror binds to known connection IDs.
- **Inside or outside the network.** Steps that call the Databricks workspace (UC setup, new-table check, N4) need the
  workspace URL to be reachable. They run only with `-InsideNetwork`, from a VNet-connected runner, or with
  `-AllowPublicAccess` when the workspace also allows public access.

## Repository layout

```
Invoke-All.ps1            Orchestrator: runs the phases in dependency order (parallel branches)
infra/Deploy-Infra.ps1    Optional: builds all prerequisite Azure/Databricks infrastructure from scratch
scripts/00..99-*.ps1      One script per phase; each runs standalone and is idempotent
lib/FabricRest.psm1       Fabric REST client (auth, retry/backoff, LRO polling, pagination)
lib/Common.psm1           Config, state, logging, Az/Databricks/OneLake/SQL helpers
config/env.sample.json    Config template (copy to env.json; git-ignored)
tests/                    Pester unit tests (mocked; no cloud calls)
state/ logs/ payloads/    Run output (git-ignored)
```

## Phases

| Script | Does | Where it runs |
|---|---|---|
| `00-Prereqs` | Sign in, register `Microsoft.PowerPlatform`, smoke-test Fabric REST, resolve the capacity, check the permission matrix | Anywhere |
| `10-Network` | Creates the gateway subnet (delegated to `Microsoft.PowerPlatform/vnetaccesslinks`) and its NSG. Nothing else in the VNet is touched. | Anywhere |
| `20-Dns` | Links `privatelink.azuredatabricks.net` to the VNet, checks the A record against the private endpoint NIC IP, and reports Databricks `publicNetworkAccess` | Anywhere |
| `30-UnityCatalog` | Enables metastore external data access; creates catalog `mirror_test`, schema `sales`, table `orders` (2 rows); grants to the service principal | `-InsideNetwork` |
| `40-FabricWorkspace` | Creates the workspace on the capacity, provisions the workspace identity, and adds it as Contributor | Anywhere |
| `50-FabricGateway` | Creates the VNet data gateway in the delegated subnet | Anywhere |
| `60-StorageTrustedAccess` | Adds the resource instance rule for the Fabric workspace; grants Storage Blob Data Reader on the container (or folder ACLs) | Anywhere |
| `70-FabricConnections` | Discovers connection types; creates the Databricks connection (gateway, service principal) and the ADLS connection (workspace identity), both with the connection test on | Anywhere |
| `80-Mirror` | Creates the mirrored catalog bound to both connections; runs a metadata refresh and waits for sync | Anywhere |
| `90-Validate` | Checks the gateway, connection, metadata refresh, shortcuts and SQL endpoint sync; reads data (`COUNT(*)`). Optional: new-table pickup, auto-sync, VNet flow logs | Anywhere; some checks need `-InsideNetwork` |
| `91-NegativeTests` | N1–N4: break one hop, expect failure, restore in `finally`, expect recovery | Anywhere; N4 needs `-InsideNetwork` |
| `99-Teardown` | Deletes what the test created, in reverse order | Anywhere |

Dependency order used by `Invoke-All.ps1`:

```
00 ─┬─ A: 10 Network → 20 DNS → 50 Gateway ─┐
    ├─ B: 30 Unity Catalog (-InsideNetwork) ─┼─ 70 Connections → 80 Mirror → 90 Validate → 91 Negative
    └─ C: 40 Workspace → 60 Storage trust ──┘
```

## Prerequisites

**Tools**
- PowerShell 7.2+ and `ThreadJob` (parallel runs).
- Az modules: `Az.Accounts`, `Az.Network`, `Az.PrivateDns`, `Az.Storage`, `Az.Resources`, `Az.KeyVault`.
- Azure CLI, required for `infra/Deploy-Infra.ps1` and `-AuthMode AzCli`.
- Optional:
  - `SqlServer` (`Invoke-Sqlcmd`). Without it, SQL checks fall back to `System.Data.SqlClient` with an Entra token.
  - `Az.OperationalInsights` for the VNet flow-log check.
  - Pester 5+ for the unit tests.

**Environment.** You can bring your own, or create it with `infra/Deploy-Infra.ps1`. You need:
- An active Fabric F SKU capacity. The tenant setting *Service principals can use Fabric APIs* must be enabled for the
  identity that runs the scripts.
- A VNet-injected Premium Databricks workspace with Unity Catalog, a front-end (`databricks_ui_api`) private endpoint
  and a SQL warehouse.
- An ADLS Gen2 account (hierarchical namespace) behind the UC external location. Its firewall must be on
  (`defaultAction = Deny`) and `publicNetworkAccess = Enabled` ("selected networks"); resource instance rules don't
  work when it's Disabled.
- A service principal that Fabric uses to connect to Databricks, added to the workspace. Its secret is in Key Vault.
- A free /27 (or larger) range in the VNet for the gateway subnet.

**Permissions** for the identity that runs the scripts (phase 00 checks them and names any missing role):

| Scope | Role |
|---|---|
| VNet | Network Contributor (subnet, NSG, `subnets/join` for the gateway) |
| Private DNS zone | Private DNS Zone Contributor |
| Storage account | Storage Account Contributor, plus Owner, User Access Administrator or RBAC Administrator (role assignment), or Storage Blob Data Owner (ACL mode) |
| Key Vault | Key Vault Secrets User (to read the service principal secret) |
| Fabric | Capacity admin or contributor on the F SKU capacity |
| Databricks | Metastore admin (to enable external data access), or have it enabled beforehand |

## Setup

### Option A: build everything from scratch

1. Create `config/env.json` with only `tenantId` and `subscriptionId`.
2. Sign in with both `az login` and `Connect-AzAccount`, as a user who can create app registrations and is a Databricks
   metastore admin.
3. Run:

```powershell
./infra/Deploy-Infra.ps1   # defaults: westus3, rg-fabric-dbx-mirror, VNet 10.82.0.0/16, capacity aminfabric0
./infra/Deploy-Infra.ps1 -Location eastus2 -ResourceGroup rg-x -VnetPrefix 10.90.0.0/16 `
  -HostSubnetPrefix 10.90.10.0/24 -ContainerSubnetPrefix 10.90.20.0/24 -PeSubnetPrefix 10.90.30.0/24 `
  -GatewaySubnetPrefix 10.90.40.0/27 -CapacityName mycap
```

It creates the following in one resource group:
- VNet with host, container and private-endpoint subnets, plus a NAT gateway.
- VNet-injected Premium Databricks, with public access on so a non-VNet machine can run the UC phases.
- Front-end private endpoint and the private DNS zone (not linked; phase 20 creates the link).
- Firewalled ADLS Gen2 account (default Deny, bypass None).
- UC access connector with its resource instance rule, a storage credential and an external location.
- Key Vault holding the secret of a new test service principal.
- A small SQL warehouse.

It then fills in the rest of `config/env.json`, and is idempotent.

> Note: in tenants whose governance policy forces `publicNetworkAccess = Disabled` on storage and Key Vault, the script
> tags them `SecurityControl=Ignore` so that public access stays at "selected networks". The Key Vault firewall allows
> this machine's public IP (auto-detected, or set it with `-ClientIp`).

### Option B: use existing infrastructure

```powershell
Copy-Item config/env.sample.json config/env.json   # env.json is git-ignored
```

Fill in the placeholders:

| Section | Keys |
|---|---|
| `network` | VNet and resource group, gateway subnet name and prefix, NSG name, DNS zone resource group, private endpoint name. Set `dnsResolverVnetId` if the VNet uses custom DNS: the gateway uses the VNet's DNS settings, so the zone must be linked where the resolver lives. |
| `databricks` | Workspace resource ID and URL, SQL warehouse ID, catalog and schema names, external location URL |
| `storage` | Account, container, folder; `accessMode` is `Rbac` (container-scoped Storage Blob Data Reader) or `Acl` (`r-x` on the folder, `--x` on parents) |
| `fabric` | Capacity display name and item names. Leave the `*Type`, `*CreationMethod` and `*Parameter` keys `null`; phase 70 stops and tells you which one to set if discovery is ambiguous. |
| `identity` | Service principal client ID and Key Vault secret URI |
| `validation` | `expectedOrderCount`; `logAnalyticsWorkspaceId` (optional, enables the flow-log check) |

Set the storage account's `networkRuleSet.bypass` to `None` (see N3 below).

## Run

### Authentication (`-AuthMode`)

| Mode | Behaviour |
|---|---|
| `Existing` (Invoke-All default) | Reuses the current Az PowerShell context |
| `ServicePrincipal` | Signs in as `identity.spnClientId`. The secret comes from `$env:FABRIC_DBX_SPN_SECRET`, or from Key Vault through an existing context. |
| `Interactive` | `Connect-AzAccount` in the browser |
| `AzCli` | Reuses the Azure CLI login. Each phase process reconnects Az PowerShell with fresh CLI tokens. |

### Full run

```powershell
cd fabric-dbx-mirror-test
./Invoke-All.ps1                                    # from outside the network (skips 30 and the UC parts of 90/91)
./Invoke-All.ps1 -InsideNetwork                     # from a VNet-connected runner
./Invoke-All.ps1 -AuthMode AzCli -InsideNetwork -AllowPublicAccess -Sequential   # what the reference deployment used
```

| Switch | Effect |
|---|---|
| `-AuthMode` | See the table above |
| `-InsideNetwork` | Also runs phase 30 and the Databricks-side steps of 90/91 |
| `-AllowPublicAccess` | The workspace also allows public access: 20 warns instead of failing, and the `-InsideNetwork` steps run even though the URL resolves publicly |
| `-Sequential` | No parallel branches (easier-to-read logs) |
| `-SkipNegative` | Stops after 90 |
| `-IncludeAutoSync` | 90 also waits more than 15 minutes for an automatic sync without a manual refresh |

Completed phases are fast on re-runs, so after a failure, fix the cause and run the same command again.

### Single phases

```powershell
$env:FABRIC_DBX_AUTH = 'AzCli'          # only when using the Azure CLI login
$env:FABRIC_DBX_ALLOW_PUBLIC = '1'      # only when the workspace allows public access
./scripts/90-Validate.ps1 -InsideNetwork
pwsh -NoProfile -Command "& ./scripts/91-NegativeTests.ps1 -Tests N2,N3"   # comma lists need -Command, not -File
```

### Negative tests (91)

Each test checks a baseline, breaks one hop, polls the probe until it fails (`-BreakTimeoutMinutes`, default 10),
restores the hop in `finally`, then waits for recovery (`-RecoveryTimeoutMinutes`, default 15). A test passes only if
it both fails and recovers.

| Test | Break | Probe | Notes |
|---|---|---|---|
| N1 | Remove the private DNS zone link | Metadata refresh | Runs only if phase 20 created the link (removing a shared link breaks Databricks compute). Skipped while Databricks public access is Enabled, because resolution falls back to the public endpoint. |
| N2 | NSG deny 443 from the gateway subnet to the private endpoint | Metadata refresh | Proves the gateway uses the private endpoint, whatever the public access setting |
| N3 | Remove the Fabric resource instance rule | Read bytes of a parquet file through OneLake | Requires storage bypass `None`. With `AzureServices`, Fabric reads through the trusted-services exception without the rule, so N3 is skipped and phase 60 warns. A directory listing doesn't touch storage, so the probe reads a file. |
| N4 | Revoke `EXTERNAL USE SCHEMA` | Metadata refresh and listing | `-InsideNetwork`. Fabric may cache credentials, so this can take longer than the default window. |

Results from the reference deployment (westus3): N2 and N3 passed; N1 was skipped (public access on); N4 didn't fail
within 10 minutes.

### Troubleshooting

- **`CapacityNotActive`**: the F SKU capacity is paused. Resume it in the Azure portal, or with
  `az rest --method post --url "https://management.azure.com/<capacityId>/resume?api-version=2023-11-01"`.
- **Gateway cold start**: the gateway sleeps after `gatewaySleepMinutes` idle minutes, so its first call can take
  several minutes. The timeouts allow for this.
- **Connection test fails in 70**:
  - Databricks connection: check DNS (phase 20), the NSG, and that the service principal is in the workspace.
  - ADLS connection: role or rule propagation takes a few minutes, and phase 70 retries.
- **Key Vault 403 from this machine**: your public IP changed. Re-run `Deploy-Infra.ps1`, or pass `-ClientIp`.

## Outputs

- `state/state.json`: resource IDs, plus a `created` flag per resource (teardown uses it).
- `state/connection-types.json`: the discovered Fabric connection types.
- `payloads/`: request bodies, with secrets redacted.
- `logs/`: the run log, `validation-<ts>.md` and `negative-<ts>.md` reports.

## Teardown

```powershell
./scripts/99-Teardown.ps1 -WhatIf                                         # preview
./scripts/99-Teardown.ps1 -Confirm:$false                                 # delete what this test created
./scripts/99-Teardown.ps1 -Confirm:$false -DropCatalog -InsideNetwork     # also drop the UC test catalog
```

Teardown deletes resources in reverse order: mirror, connections, gateway, workspace, storage rule and role, DNS link,
then subnet and NSG. Resources that already existed are left alone. If the subnet delete fails because of a lingering
service association link, it retries for up to 30 minutes and then reports it as pending.

If you used `Deploy-Infra.ps1`, also:
1. Drop the UC external location and storage credential.
2. Delete the resource group (`az group delete -n rg-fabric-dbx-mirror --yes`).
3. Delete the `sp-fabric-dbx-mirror` app registration.

The F SKU capacity isn't created by these scripts; pause it when you're done.

## Unit tests

```powershell
Invoke-Pester -Path tests -Output Detailed
```

The tests cover the REST client and helpers with mocked HTTP calls; no cloud resources are touched.
