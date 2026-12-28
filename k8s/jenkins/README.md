# Jenkins

CI for AldiApps, at `jenkins.aldiab.ai.id`. It runs pipelines in Pods of their own and writes image tags to this repo, which ArgoCD deploys. It has two jobs, both from AldiApps `ecommerce/assistant-service` (SPEC §12):

| Job | Runs | Does |
|---|---|---|
| `assistant-service` | When `main` changes under that folder | `Jenkinsfile`: test, eval, build, release, smoke test |
| `assistant-eval-weekly` | Mondays at about 03:00 WIB, or by hand | `Jenkinsfile.scheduled`: the eval of the commit in production. It releases nothing |

Everything Jenkins knows is in [`values.yaml`](values.yaml), through Configuration as Code: plugins with pinned versions, the GitHub credential, and the jobs. Changes made in Jenkins' pages are lost when it restarts. To change something, edit `values.yaml` and run the `helm upgrade` below again.

| File | What |
|---|---|
| [`namespace.yaml`](namespace.yaml) | Namespace `jenkins` |
| [`storage.yaml`](storage.yaml) | Jenkins' home (8Gi, `/var/lib/aldi/jenkins`) and Maven's cache for builds (5Gi, `/var/lib/aldi/jenkins-maven`) |
| [`rbac.yaml`](rbac.yaml) | Lets build Pods read the `assistant-service` Deployment, for the smoke test and to know which commit the weekly eval plays. Nothing else |
| [`values.yaml`](values.yaml) | The `jenkins/jenkins` Helm chart 5.15.21 (Jenkins 2.580.3 LTS, JDK 25) |

Memory: the controller asks for 768Mi (limit 1280Mi). A build Pod asks for about 1.9Gi (limits 4.6Gi), and lives only while a build runs.

## Before

AldiServer needs more inotify instances than Ubuntu's default of 128. Without them, `kubectl logs -f` fails with `failed to create fsnotify watcher: too many open files`, and so can tools inside Pods that watch files. Once per server; it survives reboots:

```bash
echo 'fs.inotify.max_user_instances=1024' | sudo tee /etc/sysctl.d/90-inotify.conf
echo 'fs.inotify.max_user_watches=524288' | sudo tee -a /etc/sysctl.d/90-inotify.conf
sudo sysctl --system | grep inotify
```

## Install

Run on AldiServer, from a clone of this repo. [`install.sh`](install.sh) does steps 1 to 5 in one go, asking for the two tokens without showing them, and is safe to run again:

```bash
bash k8s/jenkins/install.sh
```

The same steps by hand:

1. Folders for the data. Jenkins runs as uid 1000:

   ```bash
   sudo mkdir -p /var/lib/aldi/jenkins /var/lib/aldi/jenkins-maven
   sudo chown 1000:1000 /var/lib/aldi/jenkins
   ```

2. Namespace, storage and RBAC. `rbac.yaml` goes into the `assistant` namespace, which [Add assistant-service](../../apps/ecommerce/README.md#add-assistant-service) creates first:

   ```bash
   kubectl apply -f k8s/jenkins/namespace.yaml -f k8s/jenkins/storage.yaml -f k8s/jenkins/rbac.yaml
   ```

3. Two GitHub tokens, made on GitHub under *Settings → Developer settings*:
   - **Fine-grained token**, repository `aldiCovo/AldiDevOps` only, permission *Contents: Read and write*. Jenkins pushes image tags with it.
   - **Classic token** with only `write:packages`. Kaniko pushes images to GHCR with it, since GHCR doesn't take fine-grained tokens.

4. The Secrets. `read -rs` keeps the tokens out of the shell history and off the screen:

   ```bash
   read -rs -p "Fine-grained token (AldiDevOps): " GH_TOKEN; echo
   read -rs -p "Classic token (write:packages): " GHCR_TOKEN; echo
   kubectl create secret generic jenkins-github -n jenkins --from-literal=token="$GH_TOKEN"
   kubectl create secret docker-registry jenkins-ghcr -n jenkins \
     --docker-server=ghcr.io --docker-username=aldiCovo --docker-password="$GHCR_TOKEN"
   unset GH_TOKEN GHCR_TOKEN

   # The eval uses the bot's Gemini key, and the smoke test assistant-service's token.
   GEMINI_KEY=$(kubectl get secret chat-gemini -n chat -o jsonpath='{.data.api-key}' | base64 -d)
   TOKEN=$(kubectl get secret assistant-internal-token -n assistant -o jsonpath='{.data.token}' | base64 -d)
   kubectl create secret generic jenkins-gemini -n jenkins --from-literal=api-key="$GEMINI_KEY"
   kubectl create secret generic jenkins-assistant-token -n jenkins --from-literal=token="$TOKEN"
   unset GEMINI_KEY TOKEN

   # Jenkins' own login.
   kubectl create secret generic jenkins-admin -n jenkins \
     --from-literal=jenkins-admin-user=admin --from-literal=jenkins-admin-password="$(openssl rand -base64 24)"
   ```

5. Jenkins:

   ```bash
   helm repo add jenkins https://charts.jenkins.io && helm repo update jenkins
   helm upgrade --install jenkins jenkins/jenkins --namespace jenkins --version 5.15.21 -f k8s/jenkins/values.yaml
   kubectl rollout status statefulset/jenkins -n jenkins --timeout=10m
   ```

6. Open it to the internet, behind a login:
   - In the Cloudflare dashboard, add a Public Hostname to the tunnel: `jenkins.aldiab.ai.id`, type `HTTP`, service `traefik.traefik.svc.cluster.local:80`, like Grafana's.
   - In *Zero Trust → Access → Applications*, add a self-hosted application for `jenkins.aldiab.ai.id`, with a policy that allows only your own email.
   - Then Jenkins asks for its own login: user `admin`, with the password from:

   ```bash
   kubectl get secret jenkins-admin -n jenkins -o jsonpath='{.data.jenkins-admin-password}' | base64 -d; echo
   ```

## First build

Right after the install, polling starts build #1 at once. It passes in seconds but skips every stage, because a first build has no changes to compare against. So once AldiApps has the `Jenkinsfile`, start the job once with **Build with Parameters → FORCE**. After that, every commit to `main` under `ecommerce/assistant-service/` builds by itself within 5 minutes.

A build's eval report, its summary as JSON and the service's log are under the build's *Artifacts*. Unit tests and the eval questions are under *Tests*, each failure starting with its reason. The scores also go to Pushgateway (`apps/ecommerce/monitoring/exporters.yaml`), for the **Eval** row of Grafana's **Asisten AI** dashboard.

## The weekly eval

`assistant-eval-weekly` plays the 40 eval questions against the commit in production, in a Pod of its own with the fixture catalog, to notice when Gemini answers worse without any push. Its scores are in the **Eval** row of Grafana's **Asisten AI** dashboard, and the alerts `AssistantEvalDrift`, `AssistantEvalIncomplete` and `AssistantEvalMissing` go to Telegram ([Alerts](../../apps/ecommerce/README.md#alerts)).

- **Start it by hand** with **Build Now**, for example after Google announces a model change, or after a fix: a drift alert lasts until the next run that passes. Each run uses about 40 calls of the free Gemini quota that the chat bot shares.
- **Change the schedule** in `values.yaml` (the `cron` line), then run the `helm upgrade` of step 5. If runs come more than 8 days apart, raise `AssistantEvalMissing` in `apps/ecommerce/monitoring/alert-rules.yml` too.

## When it goes wrong

| Sign | Cause | Fix |
|---|---|---|
| `jenkins-0` in `Init:CrashLoopBackOff`, init log `UnknownHostException: updates.jenkins.io` | The office router's large DNS answers, without EDNS (AldiApps BUG-001) | `controller.dnsConfig` with `edns0` is in `values.yaml`. After `helm upgrade`, delete `jenkins-0` so the StatefulSet makes it again |
| Build ends `ABORTED` after `Agent was removed`; earlier `Container [...] terminated [OOMKilled]` | A build container passed its memory limit | Raise that container's limit in the `Jenkinsfile`. kaniko: 3Gi with `--compressed-caching=false` |
| `assistant-eval-weekly` stops at `version` | The Deployment's image tag isn't a commit, or `rbac.yaml` isn't applied | `kubectl get deploy assistant-service -n assistant -o jsonpath='{..image}'` |
| Build log says `the eval's scores didn't reach Pushgateway` | Pushgateway is down or not deployed. The release goes on | `kubectl get pods -n monitoring -l app=pushgateway`. The next build pushes again |
| `kubectl logs -f` says `too many open files` | inotify limit | See [Before](#before) |

## Upgrade

Change the chart version, the image tag or the plugin versions in `values.yaml`. Plugins must suit the Jenkins version: check them against `https://updates.jenkins.io/update-center.actual.json?version=<jenkins version>`. Then run step 5 again.
