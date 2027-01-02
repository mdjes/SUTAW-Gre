# ------------------------------------------------------------------ REST API v1 (same handlers as the panel, under /api/v1/)
TOKEN_RATE = 120    # requests per minute and token
ERROR_CODES = {400: "bad_request", 401: "unauthorized", 403: "forbidden", 404: "not_found", 409: "conflict", 429: "rate_limited", 500: "internal", 504: "timeout"}


def page(items, query, sortable):
    """{items, total, limit, offset} with ?limit, ?offset and ?sort=field or -field."""
    try:
        limit, offset = int(query.get("limit", 50)), int(query.get("offset", 0))
    except ValueError:
        raise ValueError("limit and offset must be numbers") from None
    if not 1 <= limit <= 200 or offset < 0:
        raise ValueError("limit must be 1-200 and offset 0 or more")
    key = query.get("sort")
    if key:
        if key.lstrip("-") not in sortable:
            raise ValueError("sort must be one of: " + ", ".join(sortable))
        k = key.lstrip("-")
        some = sorted((x for x in items if x.get(k) is not None), key=lambda x: x[k], reverse=key[0] == "-")
        items = some + [x for x in items if x.get(k) is None]
    return {"items": items[offset:offset + limit], "total": len(items), "limit": limit, "offset": offset}


def prometheus(tunnels, sv):
    out = []

    def metric(name, kind, text, rows):
        rows = [(lab, v) for lab, v in rows if v is not None]
        if rows:
            out.extend([f"# HELP sutaw_{name} {text}", f"# TYPE sutaw_{name} {kind}"])
            out.extend(f"sutaw_{name}{{{','.join(chr(44).join([f'{k}={json.dumps(str(x), ensure_ascii=False)}']) for k, x in lab.items())}}} {v}" if lab else f"sutaw_{name} {v}" for lab, v in rows)
    lab = {t["id"]: {"id": t["id"], "tunnel": t["name"], "type": t["type"]} for t in tunnels}

    def per(fn):
        return [(lab[t["id"]], fn(t)) for t in tunnels]
    metric("tunnel_up", "gauge", "1 when the tunnel answers", per(lambda t: None if t["status"] in ("disabled", "checking") else int(t["status"] == "online")))
    metric("tunnel_health_score", "gauge", "Health score 0-100", per(lambda t: t["health"]["score"]))
    metric("tunnel_rtt_ms", "gauge", "Last ping time through the tunnel", per(lambda t: t["rtt"]))
    metric("tunnel_loss_percent", "gauge", "Lost pings in the last minute", per(lambda t: t["loss"]))
    metric("tunnel_receive_bytes_total", "counter", "Bytes received on the tunnel interface", per(lambda t: t["rx"]))
    metric("tunnel_transmit_bytes_total", "counter", "Bytes sent on the tunnel interface", per(lambda t: t["tx"]))
    metric("tunnel_connections", "gauge", "Tracked connections through the tunnel", per(lambda t: t["conns"]))
    metric("node_connected", "gauge", "1 when the other server reports to this panel", per(lambda t: int(t["link"]["up"])))
    metric("server_cpu_percent", "gauge", "CPU use of the panel server", [({}, sv.get("cpu"))])
    metric("server_memory_used_bytes", "gauge", "Memory in use", [({}, sv.get("mem_used"))])
    metric("server_memory_total_bytes", "gauge", "Memory installed", [({}, sv.get("mem_total"))])
    metric("server_conntrack_entries", "gauge", "Tracked connections on the server", [({}, sv.get("conntrack"))])
    metric("info", "gauge", "Installed version", [({"version": HELPER_VERSION, "role": sv["role"]}, 1)])
    return "\n".join(out) + "\n"


# (method, path, summary, {body field: (type, text)})
API_DOC = (
    ("GET", "health", "Short status for uptime checks", None), ("GET", "server", "The panel server", None), ("GET", "nodes", "Servers on the other side", None),
    ("GET", "protocols", "Tunnel types", None), ("GET", "metrics", "Prometheus metrics (text)", None),
    ("GET", "tunnels", "Tunnels. Filters: status, type, q", None), ("GET", "tunnels/{id}", "One tunnel", None),
    ("POST", "tunnels", "Add a tunnel (Iran panel). Returns the command to run on the other server", {"peer": ("string", "IPv4 of the other server"), "ports": ("string", "for example: 2050 2080:443"), "name": ("string", ""), "type": ("string", "tunnel type id")}),
    ("POST", "invites", "One-time join command for a new server", {"ports": ("string", ""), "name": ("string", ""), "type": ("string", "")}),
    ("DELETE", "tunnels/{id}", "Delete a tunnel on both servers", None), ("POST", "tunnels/{id}/enable", "Start or stop a tunnel", {"on": ("boolean", "")}),
    ("POST", "tunnels/{id}/heal", "Forget earlier automatic attempts on a tunnel and try again now", None),
    ("POST", "tunnels/{id}/ports", "Replace the forwarded ports", {"ports": ("string", "")}),
    ("POST", "tunnels/{id}/type", "Change the tunnel type on both servers", {"type": ("string", ""), "port": ("string", "tunnel port, empty for the default"), "dial": ("string", "iran or foreign"), "domain": ("string", "DNS type only: delegated domain, empty for direct")}),
    ("POST", "tunnels/{id}/test", "Start the full test; read the result with GET", None), ("GET", "tunnels/{id}/test", "State and result of the last test", None),
    ("POST", "tunnels/{id}/tune", "Change Backhaul settings on both servers", {"tune": ("string", "for example: profile=speed,pool=32; empty for the defaults")}),
    ("POST", "tunnels/{id}/via", "Route a tunnel through relay servers; preview returns the command for each relay", {"hops": ("array", "relay IPv4s from this server outwards, empty for direct"), "preview": ("boolean", "")}),
    ("POST", "tunnels/{id}/share", "Share the ports of a tunnel with other tunnels (load balancing or standby)", {"members": ("array", "{id, weight} of each tunnel taking part"), "mode": ("string", "rr, source or standby")}),
    ("POST", "tunnels/{id}/acl", "Restrict who may use the forwarded ports (new connections only); preview returns the firewall rules", {"allow": ("array", "IPv4 addresses or ranges; empty for everyone"), "block": ("array", "IPv4 addresses or ranges"), "preview": ("boolean", "")}),
    ("POST", "nettool", "Ping, TCP, DNS, traceroute or MTU test from this server or from the other end of a tunnel", {"tool": ("string", "ping, tcp, dns, trace or mtu"), "host": ("string", "IP or host name"), "port": ("integer", "for tcp"), "tunnel": ("integer", "run on the other server of this tunnel")}),
    ("GET", "tunnels/{id}/config", "The Backhaul or REALITY config this server runs, secrets hidden", None),
    ("GET", "cores", "The programs tunnel types run on: version, integrity, memory, tunnels using them", None),
    ("POST", "cores", "Install or remove a core on this server", {"action": ("string", "install or remove"), "core": ("string", "gost, backhaul, backpack, xray, udp2raw, frp, rathole, hysteria, wireguard, openvpn or iodine")}),
    ("POST", "tunnels/{id}/benchmark", "Compare tunnel types on the real path", {"types": ("array", "tunnel type ids"), "secs": ("integer", "1-10")}),
    ("GET", "tunnels/{id}/benchmark", "Running and past comparisons", None), ("GET", "tunnels/{id}/history", "Traffic and latency. range: 24h, 7d, 30d", None),
    ("GET", "events", "Events. Filters: kind, level, tunnel", None),
    ("GET", "incidents", "Outages and faults with what was measured and done", None), ("GET", "incidents/{id}", "One incident with the recorded minutes around it", None),
    ("GET", "alerts", "Alert rules and channels, without secrets", None), ("GET", "backups", "Backups on this server (owner)", None), ("POST", "backups", "Make a backup now (owner)", None),
)


def openapi(base):
    paths = {}
    for method, path, text, fields in API_DOC:
        op = {"summary": text, "description": f"Needs role: {needed_role(method, '/api/' + path.replace('{id}', '1'))}", "responses": {"200": {"description": "OK"}, "default": {
            "description": "Error", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Error"}}}}}}
        params = [{"name": "id", "in": "path", "required": True, "schema": {"type": "integer"}}] if "{id}" in path else []
        if method == "GET" and path in ("tunnels", "nodes", "events"):
            params += [{"name": n, "in": "query", "schema": {"type": "string" if n == "sort" else "integer"}} for n in ("limit", "offset", "sort")]
        if method == "POST":
            params.append({"name": "Idempotency-Key", "in": "header", "schema": {"type": "string"}})
        if params:
            op["parameters"] = params
        if fields:
            op["requestBody"] = {"content": {"application/json": {"schema": {"type": "object", "properties": {
                k: dict({"type": v[0]}, **({"items": {"type": "string"}} if v[0] == "array" else {}), **({"description": v[1]} if v[1] else {})) for k, v in fields.items()}}}}}
        paths.setdefault("/" + path, {})[method.lower()] = op
    return {"openapi": "3.0.3", "info": {"title": "SUTAW Tunnel API", "version": "1"}, "servers": [{"url": base + "api/v1"}], "security": [{"token": []}], "paths": paths,
            "components": {"securitySchemes": {"token": {"type": "http", "scheme": "bearer"}}, "schemas": {"Error": {"type": "object", "properties": {
                "error": {"type": "object", "properties": {"code": {"type": "string"}, "message": {"type": "string"}}}}}}}}
