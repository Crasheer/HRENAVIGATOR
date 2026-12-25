# hrenvpn-xray: VLESS URI -> JSON descriptor (one object per line)
# BusyBox awk compatible. No external dependencies.

function hexval(c,   t) {
    t = tolower(c)
    return index("0123456789abcdef", t) - 1
}

function urldecode(s,   out, i, ch, h, l) {
    out = ""
    for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (ch == "%" && i + 2 <= length(s)) {
            h = hexval(substr(s, i + 1, 1))
            l = hexval(substr(s, i + 2, 1))
            if (h >= 0 && l >= 0) {
                out = out sprintf("%c", h * 16 + l)
                i += 2
                continue
            }
        }
        out = out ch
    }
    return out
}

function jesc(s,   out, i, ch) {
    out = ""
    for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (ch == "\\") out = out "\\\\"
        else if (ch == "\"") out = out "\\\""
        else if (ch == "\n") out = out "\\n"
        else if (ch == "\r") out = out "\\r"
        else if (ch == "\t") out = out "\\t"
        else out = out ch
    }
    return out
}

function lastcolon(s,   i, p) {
    p = 0
    for (i = 1; i <= length(s); i++) if (substr(s, i, 1) == ":") p = i
    return p
}

function emit(ok, reason, name, host, port, uuid, flow, sec, typ, sni, fp, pbk, sid, spx, path, hosthdr, mode, enc, extra, xpad) {
    printf "{\"ok\":%s", (ok ? "true" : "false")
    printf ",\"reason\":\"%s\"", jesc(reason)
    printf ",\"name\":\"%s\"", jesc(name)
    printf ",\"host\":\"%s\"", jesc(host)
    printf ",\"port\":\"%s\"", jesc(port)
    printf ",\"uuid\":\"%s\"", jesc(uuid)
    printf ",\"flow\":\"%s\"", jesc(flow)
    printf ",\"security\":\"%s\"", jesc(sec)
    printf ",\"type\":\"%s\"", jesc(typ)
    printf ",\"sni\":\"%s\"", jesc(sni)
    printf ",\"fp\":\"%s\"", jesc(fp)
    printf ",\"pbk\":\"%s\"", jesc(pbk)
    printf ",\"sid\":\"%s\"", jesc(sid)
    printf ",\"spx\":\"%s\"", jesc(spx)
    printf ",\"path\":\"%s\"", jesc(path)
    printf ",\"hostHeader\":\"%s\"", jesc(hosthdr)
    printf ",\"mode\":\"%s\"", jesc(mode)
    printf ",\"encryption\":\"%s\"", jesc(enc)
    printf ",\"extra\":\"%s\"", jesc(extra)
    printf ",\"xPadding\":\"%s\"", jesc(xpad)
    printf "}\n"
}

{
    line = $0
    sub(/\r$/, "", line)
    if (line !~ /^vless:\/\//) next

    rest = substr(line, 9)

    frag = ""
    p = index(rest, "#")
    if (p > 0) {
        frag = substr(rest, p + 1)
        rest = substr(rest, 1, p - 1)
    }

    query = ""
    p = index(rest, "?")
    if (p > 0) {
        query = substr(rest, p + 1)
        rest = substr(rest, 1, p - 1)
    }

    at = index(rest, "@")
    if (at < 2) {
        emit(0, "bad-uri", urldecode(frag), "", "", "", "", "", "", "", "", "", "", "", "", "", "", "", "", "")
        next
    }
    uuid = substr(rest, 1, at - 1)
    hostport = substr(rest, at + 1)

    host = ""
    port = ""
    if (substr(hostport, 1, 1) == "[") {
        p = index(hostport, "]")
        if (p > 1) {
            host = substr(hostport, 2, p - 2)
            port = substr(hostport, p + 2)
        }
    } else {
        p = lastcolon(hostport)
        if (p > 1) {
            host = substr(hostport, 1, p - 1)
            port = substr(hostport, p + 1)
        }
    }
    gsub(/^\/+|\/+$/, "", port)

    delete q
    m = split(query, arr, "&")
    for (i = 1; i <= m; i++) {
        eq = index(arr[i], "=")
        if (eq > 0) q[substr(arr[i], 1, eq - 1)] = substr(arr[i], eq + 1)
        else q[arr[i]] = ""
    }

    name = urldecode(frag)
    flow = q["flow"]
    sec = q["security"]
    typ = q["type"]
    sni = q["sni"]
    fp = q["fp"]
    pbk = q["pbk"]
    sid = q["sid"]
    spx = urldecode(q["spx"])
    path = urldecode(q["path"])
    hosthdr = urldecode(q["host"])
    mode = q["mode"]
    enc = q["encryption"]
    extra = urldecode(q["extra"])
    xpad = q["x_padding_bytes"]

    if (enc == "") enc = "none"
    if (typ == "") typ = "tcp"
    if (extra == "") extra = "{}"
    if (typ == "xhttp") {
        if (mode == "") mode = "auto"
        if (path == "") path = "/"
    }

    if (host == "" || port == "" || uuid == "") {
        emit(0, "bad-uri", name, host, port, uuid, flow, sec, typ, sni, fp, pbk, sid, spx, path, hosthdr, mode, enc, extra, xpad)
        next
    }
    if (sec != "reality" && sec != "tls") {
        emit(0, "unsupported-security:" sec, name, host, port, uuid, flow, sec, typ, sni, fp, pbk, sid, spx, path, hosthdr, mode, enc, extra, xpad)
        next
    }
    if (typ != "xhttp" && typ != "tcp") {
        emit(0, "unsupported-transport:" typ, name, host, port, uuid, flow, sec, typ, sni, fp, pbk, sid, spx, path, hosthdr, mode, enc, extra, xpad)
        next
    }
    if (sec == "reality" && (pbk == "" || sni == "")) {
        emit(0, "incomplete-reality", name, host, port, uuid, flow, sec, typ, sni, fp, pbk, sid, spx, path, hosthdr, mode, enc, extra, xpad)
        next
    }

    emit(1, "", name, host, port, uuid, flow, sec, typ, sni, fp, pbk, sid, spx, path, hosthdr, mode, enc, extra, xpad)
}
