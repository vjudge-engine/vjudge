#!/usr/bin/env python2
"""
Minimal vjudge-agent replacement in Python 2.7.
Listens on vsock port 5000 and handles sandbox commands from the host.
Protocol: length-prefixed JSON over vsock.
"""
import os
import sys
import json
import base64
import struct
import ctypes
import ctypes.util
import subprocess
import time
import signal
import resource

AF_VSOCK = 40
SOCK_STREAM = 1
VMADDR_CID_ANY = 0xFFFFFFFF
VSOCK_PORT = 5000
WORKDIR = "/sandbox"

# Load libc for raw socket operations (Python 2.7 lacks AF_VSOCK)
libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)


def create_vsock_listener(port):
    """Create, bind, and listen on a vsock socket using raw syscalls."""
    # socket(AF_VSOCK, SOCK_STREAM, 0)
    fd = libc.socket(AF_VSOCK, SOCK_STREAM, 0)
    if fd < 0:
        err = ctypes.get_errno()
        raise OSError(err, "socket() failed: errno=%d" % err)

    # struct sockaddr_vm {
    #   sa_family_t svm_family;     /* 2 bytes */
    #   unsigned short svm_reserved1; /* 2 bytes */
    #   unsigned int svm_port;      /* 4 bytes */
    #   unsigned int svm_cid;       /* 4 bytes */
    #   unsigned char svm_zero[4];  /* 4 bytes padding */
    # } = 16 bytes total
    sockaddr_vm = struct.pack("HHIIxxxx", AF_VSOCK, 0, port, VMADDR_CID_ANY)

    ret = libc.bind(fd, sockaddr_vm, len(sockaddr_vm))
    if ret != 0:
        err = ctypes.get_errno()
        libc.close(fd)
        raise OSError(err, "bind() failed: errno=%d" % err)

    ret = libc.listen(fd, 5)
    if ret != 0:
        err = ctypes.get_errno()
        libc.close(fd)
        raise OSError(err, "listen() failed: errno=%d" % err)

    return fd


def accept_connection(listen_fd):
    """Accept a connection on the vsock listener."""
    addr_buf = ctypes.create_string_buffer(16)
    addr_len = ctypes.c_int(16)
    client_fd = libc.accept(listen_fd, addr_buf, ctypes.byref(addr_len))
    if client_fd < 0:
        err = ctypes.get_errno()
        raise OSError(err, "accept() failed: errno=%d" % err)
    return client_fd


def fd_read(fd, size):
    """Read exactly size bytes from fd."""
    data = b""
    while len(data) < size:
        chunk = os.read(fd, size - len(data))
        if not chunk:
            raise IOError("Connection closed")
        data += chunk
    return data


def fd_readline(fd):
    """Read a line (up to newline) from fd."""
    data = b""
    while True:
        ch = os.read(fd, 1)
        if not ch:
            raise IOError("Connection closed")
        if ch == b"\n":
            return data
        data += ch


def fd_write(fd, data):
    """Write all data to fd."""
    while data:
        n = os.write(fd, data)
        data = data[n:]


def read_request(fd):
    """Read a length-prefixed JSON request."""
    length_str = fd_readline(fd)
    length = int(length_str)
    body = fd_read(fd, length)
    return json.loads(body)


def send_response(fd, response):
    """Send a length-prefixed JSON response."""
    body = json.dumps(response)
    fd_write(fd, "%d\n%s" % (len(body), body))


def handle_ping(payload):
    return {"status": "ok"}


def handle_stage(payload):
    """Write staged files to the sandbox working directory."""
    files = payload.get("files", {})
    has_archive = payload.get("has_archive", False)

    if not os.path.exists(WORKDIR):
        os.makedirs(WORKDIR)

    for filename, b64content in files.items():
        filepath = os.path.join(WORKDIR, filename)
        dirpath = os.path.dirname(filepath)
        if dirpath and not os.path.exists(dirpath):
            os.makedirs(dirpath)
        with open(filepath, "wb") as f:
            f.write(base64.b64decode(b64content))

    if has_archive and "additional_files.zip" in files:
        archive_path = os.path.join(WORKDIR, "additional_files.zip")
        subprocess.call(["unzip", "-o", archive_path, "-d", WORKDIR])

    return {"status": "ok"}


def run_command(command, cpu_time_limit=None, wall_time_limit=None,
                memory_limit=None, max_file_size=None, stdin_data=None,
                redirect_stderr_to_stdout=False):
    """Run a command with resource limits and capture output."""
    def set_limits():
        # Reset signal handlers to default so the process dies from the
        # signal (giving us a negative returncode) instead of Python/bash
        # catching it and exiting cleanly with code 1.
        signal.signal(signal.SIGXCPU, signal.SIG_DFL)
        if cpu_time_limit:
            soft = int(float(cpu_time_limit)) + 1
            hard = soft + 1  # hard > soft so SIGXCPU fires before SIGKILL
            resource.setrlimit(resource.RLIMIT_CPU, (soft, hard))
        if max_file_size:
            fs_bytes = int(max_file_size) * 1024  # KB to bytes
            resource.setrlimit(resource.RLIMIT_FSIZE, (fs_bytes, fs_bytes))

    stderr_target = subprocess.STDOUT if redirect_stderr_to_stdout else subprocess.PIPE

    stdin_file = None
    stdin_path = os.path.join(WORKDIR, "stdin.txt")
    if os.path.exists(stdin_path):
        stdin_file = open(stdin_path, "rb")

    wall_limit = float(wall_time_limit) if wall_time_limit else 30.0
    start_time = time.time()

    try:
        proc = subprocess.Popen(
            command,
            shell=True,
            cwd=WORKDIR,
            stdin=stdin_file,
            stdout=subprocess.PIPE,
            stderr=stderr_target,
            preexec_fn=set_limits
        )
    except Exception as e:
        if stdin_file:
            stdin_file.close()
        return {
            "stdout": "",
            "stderr": str(e),
            "metadata": {
                "status": "RE",
                "time": "0.0",
                "time-wall": "0.0",
                "memory": "0",
                "exitcode": "1"
            }
        }

    if stdin_file:
        stdin_file.close()

    # Python 2.7 compatible timeout using threading
    import threading
    result_holder = [None, None]
    def communicate_thread():
        result_holder[0], result_holder[1] = proc.communicate()

    t = threading.Thread(target=communicate_thread)
    t.start()
    t.join(wall_limit)

    if t.is_alive():
        # Wall time exceeded
        proc.kill()
        t.join(5)
        stdout_data = result_holder[0] or b""
        stderr_data = result_holder[1] or b""
        elapsed = time.time() - start_time
        return {
            "stdout": stdout_data.decode("utf-8", "replace") if stdout_data else "",
            "stderr": stderr_data.decode("utf-8", "replace") if stderr_data else "",
            "metadata": {
                "status": "TO",
                "message": "Time limit exceeded (wall)",
                "time": "%.3f" % elapsed,
                "time-wall": "%.3f" % elapsed,
                "memory": "0",
                "exitcode": str(proc.returncode or 0),
                "exitsig": str(-proc.returncode) if proc.returncode and proc.returncode < 0 else ""
            }
        }

    stdout_data = result_holder[0] or b""
    stderr_data = result_holder[1] or b""
    elapsed = time.time() - start_time

    # Determine status and exit signal
    exit_signal = -proc.returncode if proc.returncode < 0 else 0
    if proc.returncode == 0:
        status = "OK"
    elif proc.returncode < 0:
        sig = -proc.returncode
        stderr_str = stderr_data.decode("utf-8", "replace") if stderr_data else ""
        if sig == signal.SIGXCPU:
            status = "TO"
        elif sig == signal.SIGKILL and (
            (cpu_time_limit and elapsed >= float(cpu_time_limit) * 0.9) or
            "cpu time limit exceeded" in stderr_str.lower()
        ):
            # SIGKILL near CPU limit: hard RLIMIT_CPU hit or shell reported it
            status = "TO"
        elif sig == signal.SIGXFSZ:
            status = "OL"
        elif sig == signal.SIGSEGV:
            status = "SG"
        else:
            status = "SG"
    else:
        status = "RE"

    return {
        "stdout": stdout_data.decode("utf-8", "replace") if stdout_data else "",
        "stderr": stderr_data.decode("utf-8", "replace") if stderr_data else "",
        "metadata": {
            "status": status,
            "time": "%.3f" % elapsed,
            "time-wall": "%.3f" % elapsed,
            "memory": "0",
            "exitcode": str(abs(proc.returncode)),
            "exitsig": str(exit_signal) if exit_signal else ""
        }
    }


def handle_compile(payload):
    command = payload.get("command", "")
    result = run_command(
        command,
        cpu_time_limit=payload.get("cpu_time_limit"),
        wall_time_limit=payload.get("wall_time_limit", 30),
        memory_limit=payload.get("memory_limit"),
        max_file_size=payload.get("max_file_size")
    )
    if result["metadata"]["status"] == "OK":
        return {"status": "success", "output": result["stdout"]}
    else:
        meta_status = result["metadata"]["status"]
        output = result["stderr"] or result["stdout"]
        return {"status": "error", "output": output, "meta_status": meta_status}


def handle_run(payload):
    command = payload.get("command", "")
    result = run_command(
        command,
        cpu_time_limit=payload.get("cpu_time_limit"),
        wall_time_limit=payload.get("wall_time_limit", 30),
        memory_limit=payload.get("memory_limit"),
        max_file_size=payload.get("max_file_size"),
        redirect_stderr_to_stdout=payload.get("redirect_stderr_to_stdout", False)
    )
    return result


def handle_reset(payload):
    """Clear /sandbox between submissions so a restored VM can be reused cleanly."""
    import shutil
    if os.path.exists(WORKDIR):
        shutil.rmtree(WORKDIR)
    os.makedirs(WORKDIR)
    return {"status": "ok"}


def handle_shutdown(payload):
    return {"status": "ok"}


HANDLERS = {
    "ping": handle_ping,
    "reset": handle_reset,
    "stage": handle_stage,
    "compile": handle_compile,
    "run": handle_run,
    "shutdown": handle_shutdown,
}


def main():
    print("vjudge-agent (Python) starting on vsock port %d" % VSOCK_PORT)
    sys.stdout.flush()

    listen_fd = create_vsock_listener(VSOCK_PORT)
    print("vjudge-agent (Python) listening on vsock port %d" % VSOCK_PORT)
    sys.stdout.flush()

    while True:
        try:
            client_fd = accept_connection(listen_fd)
        except OSError as e:
            print("accept error: %s" % e)
            sys.stdout.flush()
            continue

        try:
            request = read_request(client_fd)
            action = request.get("action", "")
            payload = request.get("payload", {})

            handler = HANDLERS.get(action)
            if handler:
                response = handler(payload)
            else:
                response = {"status": "error", "message": "unknown action: %s" % action}

            send_response(client_fd, response)

            if action == "shutdown":
                libc.close(client_fd)
                libc.close(listen_fd)
                sys.exit(0)

        except Exception as e:
            print("Error handling request: %s" % e)
            sys.stdout.flush()
            try:
                send_response(client_fd, {"status": "error", "message": str(e)})
            except Exception:
                pass

        libc.close(client_fd)


if __name__ == "__main__":
    main()
