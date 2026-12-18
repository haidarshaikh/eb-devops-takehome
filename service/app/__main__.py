import os
import signal
import threading

from app.server import log, make_server


def main() -> None:
    port = int(os.environ.get("PORT", "8080"))
    server = make_server("0.0.0.0", port)

    def stop(signum, _frame):
        log(level="info", msg="shutting down", signal=signal.Signals(signum).name)
        # shutdown() waits for serve_forever() to return, and the signal handler runs on
        # that same (main) thread, so calling it directly here would deadlock.
        threading.Thread(target=server.shutdown).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    log(level="info", msg="listening", port=port)
    try:
        server.serve_forever()
    finally:
        server.server_close()  # joins in-flight request threads


if __name__ == "__main__":
    main()
