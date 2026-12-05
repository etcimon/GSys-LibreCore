python3 - <<'PY'
import struct
b=open('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zumini-e','rb').read();numpos=0xe00368
num=struct.unpack_from('<Q',b,numpos)[0];pos=numpos+8;names=[]
for i in range(num):
 n=b[pos];names.append(b[pos+1:pos+1+n].decode());pos+=1+n
ss=set(x[1:] if x and x[0] in 'tTwW' else x for x in names)
# actual names in kallsyms have leading type char stripped in prior parser logic differently; use substring exact ending too
extra='param_sysfs_builtin_init,sched_init_debug,swiotlb_create_default_debugfs,tk_debug_sleep_time_init,bpf_ksym_iter_register,bpf_rstat_kfunc_init,bpf_syscall_sysctl_init,bpf_map_iter_init,bpf_prog_iter_init,bpf_link_iter_init,bpf_cgroup_iter_init,fault_around_debugfs,slab_sysfs_init,pci_resource_alignment_sysfs_init,pci_sysfs_init,clk_debug_init,xdp_metadata_init,bpf_sockmap_iter_init,bpf_sk_storage_map_iter_init,jent_mod_init'.split(',')
for n in extra:
 found=n in ss or any(x.endswith(n) for x in ss)
 print(('yes' if found else 'no '),n)
PY
