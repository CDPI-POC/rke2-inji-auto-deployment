# Inji placeholder prompting update

The main script and add-on are different files. Never copy the add-on over the main script.

Extract this ZIP into `/home/mosipuser/rke2-inji-inji-apps-automation` after backing up existing scripts.

Run the main wrapper with `--inji-deploy`, or run the add-on with `--deploy`.

For the known missing `mosip.injicertify.host`, the add-on prompts before installing Certify.
For other unresolved placeholders reported in existing pod logs, run the add-on with `--repair-placeholders` to inspect recent logs, prompt for each missing value, and configure Config Server and existing Inji deployments. The log scanner only detects placeholders explicitly reported in recent logs; it cannot discover every possible property before an application starts.

Example:
`sudo env DEPLOY_USER=mosipuser INJI_CONFIG_SECRET_SOURCE=config-server ./deploy-inji-apps-addon.sh --repair-placeholders`

WARNING: review values and secrets before entering them. The tool does not print supplied values, but Kubernetes deployment environment variables are visible to users authorized to read deployments. Do not use this mechanism for passwords or tokens; use Kubernetes Secrets instead.
