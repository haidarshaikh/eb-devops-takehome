# Part 5 answers

## Q1. Migrating ~40 Ingress objects from ingress-nginx to the Gateway API with no downtime

ingress-nginx no longer gets security fixes, so I would run this as a parallel, reversible cutover, not in place.

### Approach (in order)

1. **Inventory.** Export all 40 Ingresses and count which annotations they use. Record baseline 5xx and p99 latency from nginx.
2. **Pick an implementation.** Any conformant one works. I would choose the one whose policy CRDs cover our annotations from step 1.
3. **Run both controllers side by side.** Put the Gateway on its own LB IP while nginx keeps serving. The platform team owns the Gateway, listeners and certificates. App teams own the HTTPRoutes in their namespaces. Turn on cert-manager's Gateway support and pre-issue certificates.
4. **Convert.** Run `ingress2gateway`, commit the output, and port whatever it skips by hand.
5. **Verify.** Run `curl --resolve` against the new IP and diff the responses with nginx. Rebuild dashboards and alerts before any traffic moves.
6. **Cut over one host at a time.** Lower DNS TTLs days ahead; start with low-risk internal hosts.

### What I expect to break

- Regex paths, because nginx matches them as case-insensitive prefixes.
- `rewrite-target` capture groups and the implicit trailing-slash redirects.
- Snippets, `auth-url`, rate limits and sticky sessions, which have no core equivalent.
- Long-lived connections such as websockets, because timeouts behave differently.
- IP allow-lists, if the client IP gets lost.
- Dashboards, which go quiet when the nginx metrics disappear.

### Rollback

nginx stays live until a soak period ends, so rolling back one host is a single DNS change. Deleting the Ingresses is the point of no return.
