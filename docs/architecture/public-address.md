# A public address for an agent: background and sources

_Last updated 2026-12-29. This page is background reading for item 3 of "Theurgy as the client of
the plane" on the [roadmap](../roadmap.md): giving an agent an address its owner can open in a
browser. One part is built, on a branch: the sign-in proxy, as the block `spec.access` of a
Workload (see [The sign-in](#the-sign-in)). Nothing else on this page is built. It says what each
part does, what was read in the vendors' documentation, what was run on a real cluster, and where
to read more._

## The parts, in plain terms

An agent runs as a pod inside a Kubernetes cluster. A pod has a private address that nothing
outside the cluster can reach. Four parts stand between a browser and the agent:

| Part | What it does | Who runs it |
|------|--------------|-------------|
| **DNS record** | Turns a hostname into an address. | The client, at its DNS provider. |
| **Proxy** (optional) | Receives the browser's connection in front of the cluster, hides the cluster's address and filters traffic. | The DNS provider (Cloudflare, in the design under discussion). |
| **Load balancer** | A public address that the cloud runs and bills, and that forwards connections to the cluster's nodes. | DigitalOcean, created when the cluster declares a Service of type `LoadBalancer`. |
| **Ingress controller** | A program inside the cluster that receives everything the load balancer forwards, ends TLS, and routes each hostname to the right agent. | The cluster. One controller and one load balancer serve every agent in it. |

Behind these a sign-in decides who is let in; see below.

## The load balancer

A load balancer is the only billed part of the path. One per cluster is enough, however many
agents the cluster runs, because the ingress controller behind it tells the hostnames apart.

Read in DigitalOcean's documentation on 2026-12-20 (not run by us yet):

- **Two types, two prices.** The HTTP type (`REGIONAL`) costs 12 USD a month per node. The network
  type (`REGIONAL_NETWORK`) costs 15 USD a month per node, is in public preview and has no IPv6.
  DigitalOcean's pricing page says it was last verified on 2026-12-10.
- **The default changed.** From Kubernetes 1.33.1-do.0 a new `LoadBalancer` Service gets the
  network type unless the Service carries the annotation
  `service.beta.kubernetes.io/do-loadbalancer-type: "REGIONAL"`. Our test cluster runs
  1.37.2-do.3. The figure of 12 USD in the [2026-12-18 report](../reports/2026-12-18.md) matches
  the HTTP type.
- **What the types differ in.** The network type passes connections through untouched and keeps
  the client's address. The HTTP type understands HTTP, has an idle timeout (60 seconds by
  default, set with `do-loadbalancer-http-idle-timeout-seconds`) and is the type the PROXY
  protocol needs.
- **Closing it to all but some addresses.** The annotation `do-loadbalancer-allow-rules` is
  deprecated; the Kubernetes field `loadBalancerSourceRanges` on the Service replaces it.

Not checked yet: whether `loadBalancerSourceRanges` takes effect on the network type. That decides
which type to choose, and it will be tested on a real cluster before a recommendation.

## The ingress controller

The live proof of 2026-12-05 used ingress-nginx. The Kubernetes project has since retired it: the
announcement of 2025-11-11 says maintenance ends in March 2026, with no fixes after that. It
should not go into a customer's cluster.

The project's replacement for the `Ingress` API is the Gateway API, which several maintained
controllers implement. Which one the plane installs is not decided. The choice will be made from
the project's own list of implementations and their conformance reports, linked below.

## The proxy (Cloudflare)

Proposed by the client on 2026-12-20 and agreed in outline, not built:

- Hostnames one level deep under one domain, one DNS record per agent, created by the client, with
  the proxy on.
- One origin certificate, issued by Cloudflare's origin CA, installed on each cluster as the
  default certificate. Such a certificate is trusted by Cloudflare only, not by browsers, so it
  works only while the proxy is on. Cloudflare's SSL mode must be "Full (strict)".
- The load balancer accepts only Cloudflare's published address ranges. Those ranges are shared
  by all of Cloudflare's customers, so this rule keeps strangers from reaching the cluster
  directly but is not a sign-in.
- A customer with its own domain and certificate stays possible: the hostname and the certificate
  remain settings of each Workload, and the Cloudflare-only rule is a setting of each cluster.

The Webapp holds a WebSocket open (`/api/ws`). Cloudflare proxies WebSockets and closes idle
ones after a time; the limits are on the pages linked below and have to be tested with the Webapp
before a customer uses it.

## The sign-in

> **Changed on 2026-12-29.** The owner decided that sign-in carries over from the client's
> website, which becomes a standard OpenID Connect provider, with no authentication code in the
> plane. A sign-in proxy in front of the agent was probed that day and then built on a branch as
> the block `spec.access` of a Workload (below). Two
> earlier designs are withdrawn: the gate container of 2026-12-18, and Hermes's own OpenID
> Connect sign-in as the door, described further below. That text stays as the record of what
> Hermes does, with one addition: eight API paths answer without sign-in. They, the probe and
> the build are in the [2026-12-29 report](../reports/2026-12-29.md).

**The sign-in proxy, `spec.access`.** Built on a branch on 2026-12-29. It is not merged, not
deployed and has never run on a real cluster. It is proven on the native harness only, which has
no kubelet, so no pod runs there: the harness shows the validation rules, the rendered objects,
the status and the init container's script run on the harness host.

- **What it is.** An off-the-shelf proxy, oauth2-proxy v7.15.6, runs as a second container in the
  agent's pod and does the OpenID Connect sign-in. Hermes serves the Webapp on loopback inside
  the pod, so only the proxy's port is reachable.
- **What the plane stores.** No secret. The token that Hermes accepts and the proxy's cookie
  secret are generated inside the pod at every start, so a restart of the pod signs everyone out.
- **What is registered with the issuer.** One registration per agent, of the kind OpenID Connect
  calls a public client: PKCE (S256), no secret, and the redirect address
  `https://<access.host>/oauth2/callback`, registered for exact match. The client, whose website
  is to be the issuer, agreed to this on 2026-12-29, with one sign-in for the user. Its provider
  is not built: nothing is built or tested against its issuer until it sends the address.
- **Who is let in.** One required claim with a string value.
- **Not proven.** A run on a real cluster, a refresh and a refused refresh, whether a refused
  refresh closes an open WebSocket, and a real browser.

How to use the block, its limits and the full not-proven list are under
[The sign-in proxy](../platform/workload.md#the-sign-in-proxy) on the Workload page.

**Hermes's own sign-in (withdrawn as the door).** The Hermes Webapp is the browser interface of an
agent, served by the agent's own gateway on port
9120. Hermes's documentation describes a sign-in that the Webapp enforces itself, with a generic
OpenID Connect provider among its choices. If the client's website can act as that provider, no
separate gate needs to be built in front of the agent.

Run on 2026-12-21 against the pinned Hermes v0.23.4, on a real cluster
([report](../reports/2026-12-21.md)):

| Question | Result |
|----------|--------|
| Does v0.23.4 ship the OpenID Connect provider? | Yes: the bundled plugin `self_hosted`, which registers the provider `self-hosted`. |
| What happens with the Webapp bound to a public interface and no sign-in configured? | It stays off. The gateway logs that it refuses to bind and port 9120 stays closed. |
| With an issuer and a client ID configured | The Webapp binds, `/api/status` reports `auth_required: true` and `auth_providers: ["self-hosted"]`, an unsigned request to `/` is redirected to the sign-in and an unsigned API request gets 401. |
| What does the sign-in send to the provider? | An authorization-code request with PKCE (`S256`), the scopes `openid profile email` and the callback `<address>/auth/callback`. |

Not run: a complete sign-in. That needs a real provider, which is the client's website.

What the provider has to offer, from Hermes's documentation and its configuration comments: a
discovery document at `<issuer>/.well-known/openid-configuration`, signing keys at the `jwks_uri`
it names, the authorization-code flow with PKCE, and an ID token signed with RS256 or ES256.
Hermes checks the token's issuer and audience. One client per agent, with the callback
`https://<the agent's hostname>/auth/callback`.

**Everyone the provider admits acts as the agent's owner** (from Hermes's documentation, not
run). Hermes has no roles inside the Webapp, and the Webapp includes a terminal in the agent's
container. So the provider must admit
only that agent's owner, and the conditions already on the roadmap stay: the agent without root,
a network policy proven on a real cluster, and limits on disk and processes.

## Sources

Load balancers:

- [What is load balancing?](https://www.digitalocean.com/community/tutorials/what-is-load-balancing):
  DigitalOcean's introduction to the idea. Start here.
- [Load Balancers: features](https://docs.digitalocean.com/products/networking/load-balancers/details/features/):
  what the product does, WebSockets included.
- [Load Balancers: pricing](https://docs.digitalocean.com/products/networking/load-balancers/details/pricing/):
  the two prices.
- [Configure advanced load balancer settings in Kubernetes](https://docs.digitalocean.com/products/kubernetes/how-to/configure-load-balancers/):
  every annotation, the default type, source ranges, the idle timeout.
- [Add load balancers to a Kubernetes cluster](https://docs.digitalocean.com/products/kubernetes/how-to/add-load-balancers/):
  how a Service of type `LoadBalancer` creates one.
- [Using source IP](https://kubernetes.io/docs/tutorials/services/source-ip/): Kubernetes's
  tutorial on what happens to the client's address on the way in.

Ingress:

- [Ingress NGINX retirement](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/):
  the Kubernetes project's announcement.
- [Gateway API](https://gateway-api.sigs.k8s.io/): the introduction.
- [Gateway API implementations](https://gateway-api.sigs.k8s.io/docs/implementations/list/):
  the list, with conformance reports.
- [A welcome guide for Ingress-NGINX users](https://gateway-api.sigs.k8s.io/guides/getting-started/migrating-from-ingress-nginx/):
  how to choose an implementation.

Cloudflare:

- [Cloudflare IP addresses](https://developers.cloudflare.com/fundamentals/concepts/cloudflare-ip-addresses/)
  and [the published ranges](https://www.cloudflare.com/ips/).
- [Cloudflare origin CA](https://developers.cloudflare.com/ssl/origin-configuration/origin-ca/):
  the origin certificate and the "Full (strict)" mode.
- [WebSockets](https://developers.cloudflare.com/network/websockets/) and
  [Connection limits](https://developers.cloudflare.com/fundamentals/reference/connection-limits/).
- [Advanced Certificate Manager](https://developers.cloudflare.com/ssl/edge-certificates/advanced-certificate-manager/):
  needed for hostnames more than one level deep, which is why the design keeps them one level
  deep.

The Hermes Webapp:

- [Webapp authentication](https://hermes-agent.nousresearch.com/docs/user-guide/features/webapp-auth):
  the sign-in, its providers and its cookies.
- [Configuration](https://hermes-agent.nousresearch.com/docs/user-guide/configuration): the
  `webapp` section.

These pages describe the vendors' current releases. Where this page says "run", the statement was
checked against the versions the plane pins.
