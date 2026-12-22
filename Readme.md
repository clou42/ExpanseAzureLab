# Expanse Azure Security Lab

This lab has been built for testing, learning, and teaching different attack paths and security "flaws" in Azure. Deploy it in your own tenant to explore Azure security in a controlled environment.

## Architecture

The general assets can be found in the following diagram (or as [PDF](attacks/AzureLab_ResourceOverview.pdf)):
![Resource Overview](attacks/AzureLab_ResourceOverview.png)

There is also a diagram illustrating the lab's resources, the role/permission links, and the loot reachable along the way — a kind of attack map. It might not be exhaustive, maybe you will find more ;). **Spoilers** it lives in the `attacks` folder: see [AzureLab_AttackChart.svg](attacks/AzureLab_AttackChart.svg) (also [.pdf](attacks/AzureLab_AttackChart.pdf) / [.png](attacks/AzureLab_AttackChart.png)) and [`attacks/attacks.md`](attacks/attacks.md).

## Disclaimer

This lab is intended to be rolled out in your own Azure tenant. You need fairly high privileges to roll this lab out:
1. Owner on the subscription you want to create the resources in.
2. Privileged Role Admin or something similar on tenant level, since we create a lot of Users/SPs, one of them getting "Directory Reader" access.

The Terraform script will create several resources in the configured tenant and subscription.
All custom roles and permissions are only scoped to the newly created resource groups, but keep in mind that Azure Users tend to be able to read the full tenant level user database. It is therefore advised to deploy the lab in a test tenant only, never on any productive tenant. 

**Disclaimer**: While efforts were made to keep the permissions and exploits in the lab sound and contained within sensible boundaries, **this lab creates some VERY vulnerable resources**. It comes with no warranty at all - if someone breaks into your tenant using the lab as an entry point, don't say I did not warn you :).

All Terraform related operations have to be conducted from inside the `tfscripts` folder. This is also the place to change configuration etc.

## Configuration

### terraform.tfvars

Create a copy of the `terraform.tfvars.example` file with the name `terraform.tfvars`. This will be your lab configuration.
Configure your public IPv4 addresses as `client_ips` and your `subscription_id` inside the `config` object in `terraform.tfvars`. If needed you can also change the deployment region in that file.
```hcl
client_ips = ["198.51.100.1", "203.0.113.2"]
subscription_id = "12345678-1234-1234-1234-123456781234"
```

The allowlist applies to inbound TCP/UDP on all three VMs, the Tycho SQL server, the Tycho web app, and the docking worker Function, including both apps' SCM/Kudu endpoints. Use 1–255 individual IPv4 addresses, without `/32` or other CIDR suffixes. Duplicate addresses are removed. Empty lists and invalid addresses are rejected rather than opening access. The 255-address limit leaves room for the existing Azure-services rule within SQL's 256 server firewall rules.

The docking worker continues to poll its Storage Queue after the inbound restriction is applied. Deploy the Function package from an allowlisted client IP because its SCM endpoint uses the same restriction.

Existing `client_ip = "198.51.100.1"` configurations still work. If both `client_ip` and `client_ips` are set, their addresses are combined, with the legacy address first. The first address keeps the existing SQL client firewall rule; additional addresses get separate rules. Keep the first address in place when extending an existing list.

This setting does not restrict Storage accounts, Key Vault, or the AKS API. SQL also retains its existing “Allow Azure services” rule and VNet access for lab workflows; the client allowlist is not an exclusive network boundary for the whole lab.

If you do not know your subscription_id, navigate to `Subscriptions` in the Azure Portal, choose the right subscription and copy the ID:

![Img20240628152018](images/20240628152018.png)

![Img20240628152059.png](images/20240628152059.png)


AKS uses the lab region by default. If Azure reports `AKSCapacityHeavyUsage`, you can set `aks_region = "northeurope"` inside `config` to place only the cluster in another region. Keep `region` unchanged for an existing lab. Changing the location of an existing cluster requires replacement.

You can set a name for the resource group that will be holding your lab resources via the parameter:
`resource_grp_name = "ExpanseAzureSecLab"`. While the default is fine, it might make sense to make different instances distinguishable. 

In this configuration, you can also configure the SSH keys for the `Rocinante` and `Scopuli` VMs. Just create fresh keypair(s) and put the public part in the `terraform.tfvars` file:


```hcl
rocinante_ssh_key = "ssh-rsa ..."
scopuli_ssh_key = "ssh-rsa ..."
```

You should also set a unique identifier that will be part of all user principal / service principal names to map them if needed via the parameter `lab_uniq_id`. No special characters are allowed for this parameter since it breaks resource names otherwise.

Also set an administrator password for the tycho db server via the parameter: `tycho_sa_password`.

Last, decide on how long you want your service account secrets to be valid and cofigure via the `end_date` parameter.

### users.csv

Create a copy of the `users.csv.example` file with the name `users.csv`. This will be your lab configuration for the users. 

Set passwords for your users. Be mindful of password complexity requirements in your tenant.
If needed you can also configure additional users in the `users.csv` file. The `job_title` field determines the permissions of a user. Role bindings and custom roles are defined in the `main.tf` file if you want to alter them.

The exact role-to-job mapping is a spoiler, so it is documented in [`attacks/permissions.md`](attacks/permissions.md) rather than here.

## Deployment

You will need `azure cli` and `terraform` installed locally (or use Azure Cloud Shell, not advised) to deploy the lab.

First, make sure you are logged in via `az login` (only needed in a local CLI, not in Cloud Shell)

The lab will deploy in the tenant of your currently logged-in user, check that it is the correct one!
You can double-check with:
`az account show`

### Recommended: the `deploy.sh` script

The easiest way to deploy is the `deploy.sh` wrapper. From the project root, run:

```bash
./deploy.sh
```

It runs `terraform init` and then the three Terraform apply steps in the correct order (see *Manual deployment* below for what each step does). Useful flags:

- `--auto-approve` — non-interactive deployment, skips the Terraform confirmation prompts (`./deploy.sh --auto-approve`).
- `--client-ip <ip>` — repeat to supply multiple public IPv4 addresses, e.g. `./deploy.sh --client-ip 198.51.100.1 --client-ip 203.0.113.2`.
- `--use-current-ip` — add your detected public IPv4 address to the addresses supplied by `--client-ip`.
- `--destroy` — tear the lab down again (add `--auto-approve` to skip the confirmation prompt).
- `--help` — the full option list.

IP flags replace the saved allowlist with the supplied addresses, set legacy `client_ip` to an empty string if present, and preserve the rest of `terraform.tfvars`. Without IP flags, the saved configuration is used as-is. Updating IPs through the wrapper requires Python 3 (standard library only); alternatively, edit `config.client_ips` manually. IP flags are ignored in destroy mode.

### Manual deployment (Terraform)

If you prefer to run the steps yourself — this is exactly what `deploy.sh` automates — make sure you are inside the `tfscripts` folder for the following commands.

Initialize Terraform (download necessary providers etc.)

```bash
terraform init
```

Then we deploy the user definitions. This has to happen before the other steps because of dependencies in `for_each` loops.
```bash
terraform apply -target azuread_user.users
```
Then create all the service principals, which basically clones the users into SPs. They allow for testing and playing around without needing to configure MFA:
```bash
terraform apply -target azuread_service_principal.sp
```

Afterwards, apply the rest of the TF script with:
```bash
terraform apply
```

Make sure to accept the changes (if you approve) by typing `yes` when Terraform asks for confirmation.

After successfully creating the lab environment, the `tycho_terminal_webapp_fqdn` is printed. This is the starting point for a CTF you can try.
If you instead want a VERY verbose output for direct access to all users and resources, set the `verbose` flag in the `terraform.tfvars` file to true:
```hcl
Donnager_MI_principal_id = "12345678-1234-1234-1234-123456781234"
Donnager_admin_user = "yao"
Donnager_public_IP = "198.51.100.3"
KeysToTheScopuli_MI_principal_id = "12345678-1234-1234-1234-123456781234"
Rocinante_admin_user = "kelly"
Rocinante_public_IP = "198.51.100.1"
Scopuli_admin_user = "darren"
Scopuli_public_IP = "198.51.100.2"
Users = [
  "akamal[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "aburton[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "bdraper[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "cdrummer[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "cavasarala[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "cmao[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "finaros[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "jholden[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "jmiller[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "minaros[lab_uniq_id]@[tenant-domain]:[yourpassword]",
  "nnagata[lab_uniq_id]@[tenant-domain]:[yourpassword]",
]
priv_sp_proto_client_id = "12345678-1234-1234-1234-123456781234"
priv_sp_proto_client_secret = "[redacted]"
sp_credentials = {
  "Alex" = {
    "app_id" = "0f989852-495f-4c42-8f1b-14ca655ee32d"
    "password" = "[redacted]"
  }
  "Amos" = {
    "app_id" = "ee507659-4a45-4e8d-a184-b8147448bf4a"
    "password" = "[redacted]"
  }
  "Bobbie" = {
    "app_id" = "fcb07c2c-aa6e-4327-9ee3-17e50c0de188"
    "password" = "[redacted]"
  }
  "Camina" = {
    "app_id" = "5a0d32e7-7efa-447b-8095-0c379cb1656d"
    "password" = "[redacted]"
  }
  "Chrisjen" = {
    "app_id" = "a61b8651-29f5-4400-ad06-6d199b97ab44"
    "password" = "[redacted]"
  }
  "Clarissa" = {
    "app_id" = "145fcb8e-a6b5-4013-8929-74b777719cce"
    "password" = "[redacted]"
  }
  "Filip" = {
    "app_id" = "abcf1367-cf9e-44cc-bbb0-8cd42d89feed"
    "password" = "[redacted]"
  }
  "Jim" = {
    "app_id" = "714fd878-191a-4d26-a9a9-a58254997f50"
    "password" = "[redacted]"
  }
  "Josephus" = {
    "app_id" = "4cb1e538-c654-47bb-a617-7acc0a560a1e"
    "password" = "[redacted]"
  }
  "Marco" = {
    "app_id" = "452f1e15-f17b-4106-a498-e4396fc0d81a"
    "password" = "[redacted]"
  }
  "Naomi" = {
    "app_id" = "dc9e9e82-b9df-40ee-a5ee-88c37aef3fab"
    "password" = "[redacted]"
  }
}
tenant_id = "yourtenantid"
tycho_db_sa_sp_client_id = "96a7d1d6-ce74-4fb4-b577-da55563c97fc"
tycho_db_sp_client_secret = "[redacted]"
tycho_fqdn = "[your_tycho_random_name].database.windows.net"
whitelisted_client_ips = ["198.51.100.1", "203.0.113.2"]
```
The public IPs of the VMs allow for SSH connections using the configured SSH key and the user from the output.

The verbose output also surfaces several service principals and managed identities (a privileged SP, the Tycho DB admin SP, code-execution users, and the VM managed identities) for direct access. Their exact privileges and intended access paths are spoilers - see [`attacks/permissions.md`](attacks/permissions.md).

Now the lab should be correctly configured in your Azure subscription inside the resource group you set via `resource_grp_name` (default `ExpanseAzureSecLab`).

**In case of errors when rolling out:**
First, try to run `terraform apply` again. Sometimes the Azure backend is too slow in updating information in the background and Terraform may read stale role/identity info due to Azure propagation delays. If rolling out the lab permanently does not work open an issue.

## Destroying / Clean-up
To clean up the lab, run
```bash
./deploy.sh --destroy
```
from the project root (add `--auto-approve` to skip the confirmation prompt). This is equivalent to running
```bash
terraform destroy
```
directly in `tfscripts/`.

This works like a charm and I did not have any problems in the last several iterations of the lab.

After performing the destroy, all resources and users are deleted. To redeploy, perform the deployment steps again.

### Cleanup-troubleshoot
In case something goes wrong with cleanup and not everything is cleaned up (should not happen, but let's say you internet gives out during the operation) just try again to:
```bash
terraform destroy
```

You might run into the `for each` dependency issues again here. In that case first do:
```bash
terraform apply -target azuread_user.users
terraform apply -target azuread_service_principal.sp
```
followed by an additional 
```bash
terraform destroy
```
---

## Thanks

Thanks to [Euzebius](https://github.com/Euzebius) for helping test the lab and for many great discussions. 

---

**License:** This project is licensed under GPL-3.0. See [LICENSE](LICENSE) for details.

This project is not officially affiliated with "The Expanse" brand or its rights holders—the theme is just for fun.
