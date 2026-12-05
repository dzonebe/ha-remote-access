# Turns frpc's technical log lines into the few messages a customer needs.
# Called from run.sh with -v server=..., -v url=... and -v port=...
# A state is reported once, not again on every retry.

function say(level, text) {
    if (text == last) return
    last = text
    printf "[%s] %s: %s\n", strftime("%H:%M:%S"), level, text
    fflush()
}

# frps drops spare connections it asked for during a burst of requests and frpc
# logs each one as an error. No request is lost.
/work connection pool is full/ { next }

/start proxy success/ { say("INFO", "Remote access is active: " url); next }

/invalid subdomain or token/ {
    say("WARNING", "Not active yet for " url ". Waiting for approval or payment; trying again automatically.")
    next
}

/connect to local service/ {
    say("WARNING", "Home Assistant is not answering on port " port "; it may be restarting.")
    next
}

/connect to server error|login to the server failed|i\/o timeout|connection refused|no such host|session shutdown/ {
    say("WARNING", "Cannot reach " server " right now; trying again automatically.")
    next
}

# Any other warning or error: keep the message, drop frpc's own prefixes
# (timestamp, level, source file, run id).
/\[W\]|\[E\]/ {
    msg = $0
    sub(/^[0-9-]+ [0-9:.]+ /, "", msg)
    gsub(/\[[^]]*\] ?/, "", msg)
    say("WARNING", msg)
    next
}

# Everything else ([I], [D]) is frpc reporting on itself.
