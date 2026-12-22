# WordPress, MySQL & phpMyAdmin on OpenShift

Automated OpenShift deployment of **WordPress**, **MySQL 8.0**, and **phpMyAdmin** using standalone YAML manifests, OpenShift `ImageStream`s, binary Docker builds, autoscaling for WordPress, manual scaling for MySQL/phpMyAdmin, static HTML health checks, a paused WordPress rollout after initial startup, and a scheduled **2:00 PM – 6:00 PM (`Africa/Cairo`)** access window.

## Project Structure

```text
wp-openshift/
├── 01-configmap.yaml            # Non-secret env vars for all 3 services
├── 02-secret.yaml               # Secret templates (populated at runtime by apply-all.sh)
├── 03-imagestreams-builds.yaml  # ImageStreams (local lookup) & binary BuildConfigs
├── 04-mysql.yaml                # PVC (5Gi), MySQL Deployment (manual scale), Service
├── 05-wordpress.yaml            # WordPress Deployment, Service, Edge TLS Route, HPA
├── 06-phpmyadmin.yaml           # phpMyAdmin Deployment (manual scale), Service, Route
├── 07-access-window.yaml        # RBAC, NetworkPolicies, and 2 PM / 6 PM CronJobs
└── apply-all.sh                 # Downloads/unzips WP, builds images, applies manifests
```

## Architecture & Behavior

| Component | Image Source | Scaling | Probes | Storage | External Access |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **WordPress** | `wordpress.org/latest.zip` on `php:8.2-apache` (`wordpress:latest`) | HPA: `2–6` replicas at `60%` CPU | HTTP `GET /health.html:8080` | Container FS (ephemeral) | Edge TLS Route (2 PM–6 PM) |
| **MySQL** | `quay.io/sclorg/mysql-80-c9s:latest` (`mysql:8.0`) | Manual (`replicas: 1`, `Recreate`) | TCP `3306` | `mysql-pvc` (`5Gi`, `RWO`) | Cluster-internal only |
| **phpMyAdmin** | `docker.io/library/phpmyadmin:5.2.3-apache` (`phpmyadmin:latest`) | Manual (`replicas: 1`) | HTTP `GET /health.html:8080` | `emptyDir` (`/sessions`) | Edge TLS Route (2 PM–6 PM) |

Key behaviors:
* **ConfigMap & Secrets:** Non-secret variables live in `ConfigMap/wordpress-config`. Database passwords live in `Secret/db-secret`, and the 32-byte phpMyAdmin cookie key lives in `Secret/pma-secret`.
* **Paused Rollout:** `apply-all.sh` waits for the initial WordPress rollout to finish, then runs `oc rollout pause deployment/wordpress` so future template changes wait until resumed.
* **Access Window:** `NetworkPolicy/wordpress-access-window` and `NetworkPolicy/phpmyadmin-access-window` default to closed (`ingress: []`) and are toggled daily at `14:00` and `18:00` (`Africa/Cairo`) by four `CronJob`s (`wp-allow-2pm`, `wp-deny-6pm`, `pma-allow-2pm`, `pma-deny-6pm`).
* **Non-Root Compatibility:** WordPress and phpMyAdmin listen on port `8080` with group `0` write permissions to satisfy OpenShift's `restricted-v2` SCC.

## Prerequisites

* Authenticated OpenShift CLI (`oc login <api-url>`) with permissions to create projects/resources in the target namespace
* Local CLI tools: `bash`, `curl`, `unzip`, `openssl`
* Cluster access to `https://wordpress.org/latest.zip`, `quay.io`, and `docker.io` (for image builds/imports)
* OpenShift **4.14+** (Kubernetes 1.27+) for `spec.timeZone` support