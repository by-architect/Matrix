"""Load one local Docker image, supervising both ends of a Nix image stream."""

import argparse
import fcntl
import os
from pathlib import Path
import selectors
import shutil
import signal
import subprocess as sp
import sys
import time


TIMEOUT = 25 * 60
PROGRESS = 30
GRACE = 3
RETRY_DELAY = 5
GIB = 1024 ** 3
INTERRUPTED = 0


def log(message):
    print(f"Matrix image {message}", file=sys.stderr, flush=True)


def interrupted(signum, _frame):
    # Do not raise between spawning a child and recording its process group.
    global INTERRUPTED
    INTERRUPTED = signum


def remaining(deadline):
    if INTERRUPTED:
        raise InterruptedError(f"received signal {INTERRUPTED}")
    left = deadline - time.monotonic()
    if left <= 0:
        raise TimeoutError
    return left


def docker(*args, deadline):
    return sp.run(["docker", *args], stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.PIPE,
                  text=True, timeout=min(30, remaining(deadline)))


def check_space(size, deadline):
    info = docker("info", "--format", "{{.DockerRootDir}}", deadline=deadline)
    root = Path(info.stdout.strip())
    if info.returncode or not root.is_absolute():
        raise RuntimeError(f"cannot find local Docker storage. {info.stderr.strip()}")
    # Budget for both staging the archive and unpacking its layers. Docker's
    # containerd store may live on another filesystem. Do not assume / is it.
    paths = [root, Path("/var/lib/containerd")]
    if os.geteuid() == 0:
        paths.append(root / "tmp")
    seen = set()
    for path in paths:
        if path != root and not path.is_dir():
            continue
        device = path.stat().st_dev
        if device in seen:
            continue
        seen.add(device)
        free = shutil.disk_usage(path).free
        needed = size * 2 + GIB
        log(f"storage {path} has {free / GIB:.1f} GiB free, estimated need {needed / GIB:.1f} GiB")
        if free < needed:
            raise OSError(f"insufficient space on {path}. Free at least "
                          f"{(needed - free) / GIB:.2f} GiB for Docker staging and layers, then retry.")


def signal_group(process, sig):
    try:
        os.killpg(process.pid, sig)
    except ProcessLookupError:
        pass
    except PermissionError:
        # Some restricted shells allow signalling children only by PID.
        process.send_signal(sig)


def stop_children(children):
    # A wrapper may have exited with a writer still in its group. Signal the
    # groups even in that case. systemd also owns the whole service cgroup.
    for child in children:
        signal_group(child, signal.SIGTERM)
    end = time.monotonic() + GRACE
    for child in children:
        try:
            child.wait(timeout=max(0, end - time.monotonic()))
        except sp.TimeoutExpired:
            pass
    for child in children:
        signal_group(child, signal.SIGKILL)
        child.wait(timeout=GRACE)
        if child.stdout:
            child.stdout.close()


def exit_code(status):
    return status if status >= 0 else 128 - status


def transfer(args, deadline):
    children = []
    try:
        producer = None
        command = ["docker", "load"]
        if args.archive:
            command += ["--input", args.archive]
        else:
            producer = sp.Popen([args.stream], stdin=sp.DEVNULL, stdout=sp.PIPE, start_new_session=True)
            children.append(producer)
        consumer = sp.Popen(command, stdin=producer.stdout if producer else sp.DEVNULL,
                            stdout=sp.PIPE, stderr=sp.STDOUT, start_new_session=True)
        children.append(consumer)
        if producer:
            producer.stdout.close()  # Only Docker should have the read end.
        return watch(args.ref, producer, consumer, deadline)
    finally:
        stop_children(children)


def watch(ref, producer, consumer, deadline):
    # Never wait for the producer first. The threaded tar writer can deadlock
    # on its own pipe when Docker exits, even after its stdout has closed.
    started = time.monotonic()
    report = started + PROGRESS
    output = b""
    with selectors.DefaultSelector() as selector:
        selector.register(consumer.stdout, selectors.EVENT_READ)
        while True:
            wait = min(0.2, remaining(deadline))
            if selector.get_map():
                if selector.select(wait):
                    chunk = os.read(consumer.stdout.fileno(), 65536)
                    if chunk:
                        sys.stderr.buffer.write(chunk)
                        sys.stderr.buffer.flush()
                        output = (output + chunk)[-8192:]
                    else:
                        selector.unregister(consumer.stdout)
            else:
                time.sleep(wait)
            loaded = consumer.poll()
            streamed = producer.poll() if producer else 0
            if loaded is not None:
                # Drain pending diagnostics without waiting for inherited fds.
                os.set_blocking(consumer.stdout.fileno(), False)
                while chunk := consumer.stdout.read(65536):
                    remaining(deadline)
                    sys.stderr.buffer.write(chunk)
                    output = (output + chunk)[-8192:]
                sys.stderr.buffer.flush()
                if loaded:
                    log(f"{ref} docker load failed (exit {exit_code(loaded)})")
                    return exit_code(loaded), output.lower()
                if streamed is None:
                    try:
                        streamed = producer.wait(timeout=min(GRACE, remaining(deadline)))
                    except sp.TimeoutExpired:
                        log(f"{ref} Docker exited before the stream finished")
                        return 1, b""
            if streamed:
                log(f"{ref} producer failed (exit {exit_code(streamed)})")
                return exit_code(streamed), b""
            if loaded == 0:
                return 0, output.lower()
            now = time.monotonic()
            if now >= report:
                phase = "streaming" if streamed is None else "waiting for Docker"
                log(f"{ref} {phase} after {int(now - started)}s")
                report = now + PROGRESS


def load(args):
    deadline = time.monotonic() + TIMEOUT
    with args.lock.open("rb") as lock:
        report = 0
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= report:
                    log(f"{args.ref} waiting for another Docker import or cleanup")
                    report = time.monotonic() + PROGRESS
                time.sleep(min(0.5, remaining(deadline)))
        if docker("image", "inspect", args.ref, deadline=deadline).returncode == 0:
            log(f"{args.ref} already loaded")
            return 0
        size = args.archive.stat().st_size if args.archive else int(args.size.read_text())
        for attempt in (1, 2):
            check_space(size, deadline)
            log(f"{args.ref} loading (attempt {attempt}/2, total timeout {TIMEOUT}s)")
            status, output = transfer(args, deadline)
            if status == 0:
                result = docker("image", "inspect", args.ref, deadline=deadline)
                if result.returncode == 0:
                    log(f"{args.ref} ready")
                    return 0
                log(f"{args.ref} missing after docker load. {result.stderr.strip()}")
                status = result.returncode
            if b"no space left on device" in output:
                log(f"{args.ref} free space on the Docker and containerd filesystems and try again")
                return status
            if attempt == 2 or not any(message in output for message in (
                    b"lease does not exist", b"connection reset by peer", b"context deadline exceeded")):
                return status
            log(f"{args.ref} transient Docker error, retrying in {RETRY_DELAY}s")
            time.sleep(min(RETRY_DELAY, remaining(deadline)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lock", type=Path)
    parser.add_argument("ref")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--stream")
    source.add_argument("--archive", type=Path)
    parser.add_argument("--size", type=Path)
    args = parser.parse_args()
    if args.stream and not args.size:
        parser.error("stream needs its closure size")
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    os.environ.pop("DOCKER_CONTEXT", None)
    os.environ["DOCKER_HOST"] = "unix:///run/docker.sock"
    try:
        return load(args)
    except (TimeoutError, sp.TimeoutExpired) as error:
        log(f"{args.ref} timed out (limit {TIMEOUT}s) {error}")
        return 124
    except (OSError, ValueError, RuntimeError) as error:
        log(f"{args.ref} failed. {error}")
        return 128 + INTERRUPTED if INTERRUPTED else 1


if __name__ == "__main__":
    sys.exit(main())
