---
title: Scaling
---

With [KEDA](https://keda.sh) installed in the cluster and `autoscaling.enabled: true` (default), agents are created on demand and scale to zero. Without KEDA, or with `autoscaling.enabled: false`, the chart deploys a fixed number of long-lived agents (`replicaCount`) in a Deployment.

#### How auto-scaling works

- Whenever its spec changes (image, capabilities, settings), a template Pod registers an agent named `<release>-template`, then stops without starting it. It stays offline in the pool and never receives a job: KEDA uses its capabilities to know which queued jobs this release can run (`parent` of the [Azure Pipelines scaler](https://keda.sh/docs/latest/scalers/azure-pipelines/)). Do not remove it from the pool. The Pod is named after a hash of its spec, so Argo CD and Flux replace it instead of patching an immutable Pod; with Argo CD, enable pruning to remove the previous one.
- Every `autoscaling.pollingInterval` seconds, KEDA reads the queue of the pool and creates one Kubernetes Job per pipeline job, up to `autoscaling.maxReplicas`. A low interval starts agents faster, but increases the load on the Azure DevOps API, which is rate limited.
- Each Job runs one agent with `--once`: it registers, runs one pipeline job, unregisters, and exits. Workspaces are never shared between pipeline jobs.
- An agent that receives no job within `autoscaling.idleTimeout` seconds (default 60) unregisters and exits. This cleans up agents created for a job that another agent picked up first.
- Jobs are stopped after `pipelines.timeout` seconds (default 1 hour), and their history is kept according to `pipelines.cleanup`.

Agents start in the time needed to schedule the Pod, provision its volumes (see `pipelines.cache` and `pipelines.tmpdir`), pull the image, and register: from a few seconds on a warm node, to a few minutes when a node has to be added to the cluster.

#### Scaling strategy and KEDA versions

The Azure Pipelines scaler changed how it counts jobs already assigned to an agent ("in-flight" jobs), and the KEDA [scaling strategy](https://keda.sh/docs/latest/reference/scaledjob-spec/#scalingstrategy) must match:

| KEDA version | In-flight jobs counted       | Recommended values                                                                            |
| ------------ | ---------------------------- | --------------------------------------------------------------------------------------------- |
| <= 2.19      | Always                       | `scalingStrategy: accurate` (extra agents expire after the idle timeout)                      |
| 2.20         | Never                        | `scalingStrategy: accurate`                                                                   |
| >= 2.21      | Depends on `scaleOnInFlight` | `accurate` with `scaleOnInFlight: false` (default), or `default` with `scaleOnInFlight: true` |

The chart defaults (`accurate`, `scaleOnInFlight: false`) work for all versions. The `default` strategy is required to keep warm agents on a schedule (see below).

#### Warm agents

`autoscaling.minReplicas` keeps a minimum number of agents running, even with an empty queue, so the first jobs do not wait for a Pod to start. As agents run one job and exit, KEDA starts a new one each time a warm agent is used. Idle warm agents are also recycled after `autoscaling.idleTimeout`: raise it (for example to `1800`, below `pipelines.timeout`) to limit the churn of Pods and volumes.

Warm agents are billed all the time. To keep them only during business hours, and scale to zero at night and on weekends, use `autoscaling.schedules`. Each schedule is rendered as a KEDA [cron trigger](https://keda.sh/docs/latest/scalers/cron/), combined with the Azure Pipelines trigger with `multipleScalersCalculation: max`: during the window, the number of agents is the highest of the schedule and of the queue.

```yaml
# values.yaml (extract)
autoscaling:
  minReplicas: 0
  # Required with schedules, KEDA >= 2.21
  scalingStrategy: default
  scaleOnInFlight: true
  multipleScalersCalculation: max
  # Recycle idle warm agents every 30 minutes
  idleTimeout: 1800
  schedules:
    # 2 warm agents on weekdays, from 8:00 to 19:00 Paris time
    - timezone: Europe/Paris
      start: "0 8 * * 1-5"
      end: "0 19 * * 1-5"
      desiredReplicas: 2
```

With this configuration:

- On weekdays from 8:00 to 19:00, 2 agents wait for jobs. When more jobs are queued than idle agents, KEDA adds agents up to `autoscaling.maxReplicas`.
- At night and on weekends, the cron trigger is inactive and agents only start for queued jobs, then scale back to zero.

{{< callout type="warning" >}}
The chart refuses schedules with the `accurate` strategy: this strategy only subtracts pending Jobs from the target, so KEDA would create new agents at every polling interval while warm agents are idle. With the `default` strategy, KEDA subtracts all running agents, which requires the scaler to count in-flight jobs (`scaleOnInFlight: true`, KEDA >= 2.21). With `scaleOnInFlight: true`, the trigger has no `parent`: Azure DevOps removes `matchedAgents` from a job request once an agent is assigned, so the parent filter would never count the in-flight jobs ([kedacore/keda#8507](https://github.com/kedacore/keda/issues/8507)). The scaler then counts every job of the pool: serve the pool with this Helm release only. Jobs of other agents of the same pool would make KEDA start extra agents, which expire after the idle timeout.
{{< /callout >}}

#### Custom triggers

`autoscaling.extraTriggers` adds any [KEDA trigger](https://keda.sh/docs/latest/scalers/) to the ScaledJob, for example a cron trigger with options not covered by `autoscaling.schedules`. Values are templated:

```yaml
# values.yaml (extract)
autoscaling:
  extraTriggers:
    - type: cron
      name: "{{ .Release.Name }}-release-day"
      metadata:
        timezone: Europe/Paris
        start: "0 6 1 * *"
        end: "0 22 1 * *"
        desiredReplicas: "10"
```

The same strategy constraints apply as for `autoscaling.schedules`.

#### Consolidation with Karpenter

Karpenter removes or replaces under-used nodes. A node running a job must not be disrupted, while a node with only idle agents, warm agents for example, can be. With `autoscaling.doNotDisruptDuringJob: true`, each agent annotates its own Pod with `karpenter.sh/do-not-disrupt: "true"` as soon as it starts a job; an idle agent has no annotation, and Karpenter can consolidate its node. The agent then gets SIGTERM, unregisters, and KEDA starts a new one elsewhere if the queue or `autoscaling.minReplicas` requires it.

The chart creates:

- A Role allowing the agent service account to patch Pods in the namespace.
- A [ValidatingAdmissionPolicy](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/) (Kubernetes >= 1.30) restricting that permission: the agent can only update the Pod its service account token is bound to, and only to add this annotation. Pipeline jobs run in the agent container and can read its token, this is all they can do with it.

Requirements and limits:

- Remove `karpenter.sh/do-not-disrupt` from `annotations`: with it, no agent Pod can be consolidated, and the chart refuses both.
- The service account token must be mounted in the Pod (Kubernetes default).
- Linux agents only.
- A job assigned to an agent while Karpenter is already draining its node is not protected by the annotation, which comes about a second later: on SIGTERM, the agent still waits for the running job before stopping, up to `pipelines.timeout`.
- Expiration (`expireAfter` of the NodePool) is a forced disruption in Karpenter v1: it ignores `karpenter.sh/do-not-disrupt` and drains the node, waiting up to the NodePool `terminationGracePeriod`. Set it above `pipelines.timeout`, so a running job always gets the time to finish.
- The chart requires the ValidatingAdmissionPolicy API: without it, the Role alone would let pipeline jobs patch any Pod of the namespace. Helm and Argo CD read it from the cluster; to render the chart offline (`helm template`), add `--api-versions admissionregistration.k8s.io/v1/ValidatingAdmissionPolicy`. With Argo CD, the policy and its binding are created in sync wave `-1`, before the Role.

#### Without auto-scaling

With `autoscaling.enabled: false`, `replicaCount` agents run in a Deployment. They have no idle timeout: each agent waits for a job, runs it, exits, and is restarted by Kubernetes with a clean workspace. A Helm upgrade restarts the agents, waiting for running jobs up to `pipelines.timeout`.
