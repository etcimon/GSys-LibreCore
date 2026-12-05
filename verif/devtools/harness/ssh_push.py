import sys, subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def ssh_push_file(r, local, remote):
    """Push a file by piping through ssh stdin (binary safe, no size limit)."""
    ssh_cmd = [*th.SSH_BIN, *r.base_opts(), '-T', r.host, f"cat > {remote}"]
    with open(local,'rb') as f:
        p = subprocess.run(ssh_cmd, stdin=f, capture_output=True, timeout=120)
    return p.returncode==0, p.stderr.decode(errors='replace')[-200:]

if __name__=='__main__':
    pass
