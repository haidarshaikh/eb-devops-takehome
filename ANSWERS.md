# Part 5 answers

## Q1. Migrating ~40 Ingress objects from ingress-nginx to the Gateway API with no downtime

ingress-nginx gets no more security fixes, but I wouldn't migrate in place. Both stacks run side by side and hosts move one at a time, so every step is reversible.

### Approach (in order)

1. **Inventory.** Export all 40 Ingresses and count the annotations they use. Record baseline 5xx and p99 latency from nginx.
2. **Pick an implementation.** Any conformant one works; I'd take the one whose policy CRDs cover step 1's annotations.
3. **Run both controllers.** The Gateway gets its own LB IP; nginx keeps serving. The platform team owns the Gateway, listeners and certificates; app teams own the HTTPRoutes in their namespaces. Turn on cert-manager's Gateway support and pre-issue certificates.
4. **Convert.** Run `ingress2gateway`, commit the output, port what it skips by hand.
5. **Verify.** `curl --resolve` against the new IP and diff the responses with nginx. Rebuild dashboards and alerts before any traffic moves.
6. **Cut over host by host.** Lower DNS TTLs days ahead. Start with low-risk internal hosts.

### What I expect to break

- Regex paths. nginx matches them as case-insensitive prefixes.
- `rewrite-target` capture groups and the implicit trailing-slash redirects.
- Snippets, `auth-url`, rate limits and sticky sessions: no core equivalent.
- Websockets and long-lived connections: timeouts differ.
- IP allow-lists, if the client IP gets lost.
- Dashboards, which go quiet when nginx metrics disappear.

### Rollback

nginx stays live until the soak period ends, so rolling back one host is a single DNS change. Deleting the Ingresses is the point of no return.
