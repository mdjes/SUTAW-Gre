def main(argv):
    try:
        sys.stdout.reconfigure(line_buffering=True)
    except (AttributeError, ValueError):
        pass
    if len(argv) < 2:
        die("usage: helper testserver|testclient|panel|redeem")
    cmd = argv[1]
    if cmd == "testserver":
        tid = int(argv[2])
        args = argv[3:]
        status = args[args.index("--status") + 1] if "--status" in args else None
        timeout = int(args[args.index("--timeout") + 1]) if "--timeout" in args else 900
        srv = TestServer(tid, status, timeout, "--quiet" in args)

        def stop(*_):
            srv.del_rules()
            if status:
                srv.write_status(state="cancelled")
            sys.exit(130)
        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGINT, stop)
        sys.exit(srv.run())
    if cmd == "testclient":
        sys.exit(TestClient(argv[2], "--json" in argv).run())
    if cmd == "redeem":
        redeem(*argv[2:7])
        return
    if cmd == "redeem-iran":
        redeem_iran(*argv[2:8])
        return
    if cmd == "bhecho":
        echo_server(int(argv[2]))
        return
    if cmd == "bhping":   # bhping PORT COUNT tcp|udp -> "rtt_ms loss%"
        r = echo_stats(("iran", int(argv[2]), argv[4]), int(argv[3]), 0.2, 1)
        print("-" if r["avg"] is None else round(r["avg"], 3), round(r["loss"]))
        return
    if cmd == "bpstatus":   # bpstatus NAME: succeeds while that BackPack engine holds its control connection
        sys.exit(0 if engine_connected(argv[2]) else 1)
    if cmd == "agent":
        run_agent()
        return
    if cmd == "webcert":
        try:
            WebCert().issue(argv[2] if len(argv) > 2 else "")
        except ValueError as e:
            die(str(e))
        return
    if cmd == "panel":
        run_panel()
        return
    die("unknown helper command")


if __name__ == "__main__":
    main(sys.argv)
