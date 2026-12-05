/* Copyright (c) 2026 Etienne Cimon
 * SPDX-License-Identifier: MIT
 * Syscall-only Linux virtio-net packet witness for RTL validation. */
typedef unsigned long size_t;
typedef long ssize_t;
typedef unsigned int u32;
typedef unsigned short u16;
typedef unsigned long u64;

enum {
  SYS_ioctl = 29, SYS_mount = 40, SYS_openat = 56, SYS_close = 57, SYS_read = 63,
  SYS_write = 64, SYS_pwrite64 = 68, SYS_exit = 93, SYS_nanosleep = 101,
  SYS_reboot = 142, SYS_socket = 198, SYS_sendto = 206,
  AT_FDCWD = -100, O_RDONLY = 0, O_WRONLY = 1, O_RDWR = 2, O_NONBLOCK = 2048,
  AF_INET = 2, SOCK_DGRAM = 2, IPPROTO_UDP = 17,
  SIOCSIFFLAGS = 0x8914, SIOCSIFADDR = 0x8916, SIOCGIFHWADDR = 0x8927, SIOCSIFHWADDR = 0x8924,
  SIOCETHTOOL = 0x8946, ETHTOOL_GSET = 1, DUPLEX_FULL = 1,
  IFF_UP = 1
};

static long sc0(long n){register long a7 asm("a7")=n,a0 asm("a0");asm volatile("ecall":"=r"(a0):"r"(a7):"memory");return a0;}
static long sc1(long n,long a){register long a7 asm("a7")=n,a0 asm("a0")=a;asm volatile("ecall":"=r"(a0):"r"(a0),"r"(a7):"memory");return a0;}
static long sc3(long n,long a,long b,long c){register long a7 asm("a7")=n,a0 asm("a0")=a,a1 asm("a1")=b,a2 asm("a2")=c;asm volatile("ecall":"=r"(a0):"r"(a0),"r"(a1),"r"(a2),"r"(a7):"memory");return a0;}
static long sc4(long n,long a,long b,long c,long d){register long a7 asm("a7")=n,a0 asm("a0")=a,a1 asm("a1")=b,a2 asm("a2")=c,a3 asm("a3")=d;asm volatile("ecall":"=r"(a0):"r"(a0),"r"(a1),"r"(a2),"r"(a3),"r"(a7):"memory");return a0;}
static long sc6(long n,long a,long b,long c,long d,long e,long f){register long a7 asm("a7")=n,a0 asm("a0")=a,a1 asm("a1")=b,a2 asm("a2")=c,a3 asm("a3")=d,a4 asm("a4")=e,a5 asm("a5")=f;asm volatile("ecall":"=r"(a0):"r"(a0),"r"(a1),"r"(a2),"r"(a3),"r"(a4),"r"(a5),"r"(a7):"memory");return a0;}

static size_t slen(const char*s){size_t n=0;while(s[n])n++;return n;}
static void *memset(void*d,int c,size_t n){unsigned char*p=d;while(n--)*p++=(unsigned char)c;return d;}
void *memcpy(void*d,const void*s,size_t n){unsigned char*p=d;const unsigned char*q=s;while(n--)*p++=*q++;return d;}

struct sockaddr_in{u16 family,port;u32 addr;unsigned char zero[8];};
struct ifreq{char name[16];union{struct sockaddr_in addr;short flags;unsigned char raw[24];}u;};
struct ethtool_cmd{u32 cmd,supported,advertising;u16 speed;unsigned char duplex,port,phy_address,transceiver,autoneg,mdio_support;u32 maxtxpkt,maxrxpkt;u16 speed_hi;unsigned char eth_tp_mdix,eth_tp_mdix_ctrl;u32 lp_advertising,reserved[2];};
struct timespec{long sec,nsec;};

static int outfd=-1;
static int memfd=-1;
/* Validation output channel. Note: writing the 16550 THR at 0x10000000
 * through /dev/mem was tried and abandoned: the ioremapped device-memory
 * path faults on this kernel, and /dev/mem writes are only viable for the
 * ordinary-RAM tohost page. */
static void out(const char*s){
  /* /dev/kmsg injects into the kernel log: emitted via the printk console
   * path which is proven to reach the harness UART, unlike the tty layer. */
  if(memfd>=0){char kb[160];int n=slen(s);if(n>150)n=150;memcpy(kb,"<2>",3);memcpy(kb+3,s,n);sc3(SYS_write,memfd,(long)kb,n+3);}
  /* Deliberately no /dev/console write: the tty TX drain depends on serial
   * interrupts the mock UART never raises, so tty writes eventually stall
   * the probe. kmsg alone is sufficient and proven reliable. */
}
/* Compose each marker as one complete line so it is emitted as a single
 * atomic kmsg record; values print signed so failing fds/RCs are visible. */
static void line(const char*s,unsigned long v){
  char b[180];int n=slen(s);if(n>140)n=140;memcpy(b,s,n);
  long sv=(long)v;unsigned long a=sv<0?(unsigned long)(-sv):v;
  if(sv<0)b[n++]='-';
  char d[24];int i=24;
  if(!a)d[--i]='0';else while(a){d[--i]='0'+a%10;a/=10;}
  while(i<24)b[n++]=d[i++];
  b[n++]='\n';b[n]=0;
  out(b);
}
static void msleep(long ms){struct timespec ts={ms/1000,(ms%1000)*1000000L};sc3(SYS_nanosleep,(long)&ts,0,0);}

static unsigned long field10(const char*p,int want){
  unsigned long v[16];int n=0;
  while(*p&&n<16){
    while(*p==' '||*p=='\t')p++;
    if(*p<'0'||*p>'9')break;
    unsigned long x=0;
    while(*p>='0'&&*p<='9')x=x*10+*p++-'0';
    v[n++]=x;
  }
  return want<n?v[want]:0;
}
static int counters(unsigned long*rx,unsigned long*tx){
  char b[4096];int fd=sc4(SYS_openat,AT_FDCWD,(long)"/proc/net/dev",O_RDONLY,0);
  if(fd<0)return-1;
  long n=sc3(SYS_read,fd,(long)b,sizeof(b)-1);sc1(SYS_close,fd);
  if(n<=0)return-1;b[n]=0;
  char*p=b;
  while(*p){
    while(*p==' '||*p=='\t')p++;
    if(p[0]=='e'&&p[1]=='t'&&p[2]=='h'&&p[3]=='0'&&p[4]==':'){
      *rx=field10(p+5,1);*tx=field10(p+5,9);return 0;
    }
    while(*p&&*p!='\n')p++;
    if(*p)p++;
  }
  return-1;
}
static void set_name(struct ifreq*q){const char*n="eth0";int i;for(i=0;i<15&&n[i];i++)q->name[i]=n[i];q->name[i]=0;}
static long get_link_settings(int ctl,unsigned long*speed,unsigned long*duplex){
  struct ifreq q;struct ethtool_cmd ec;void*ep;
  memset(&q,0,sizeof(q));memset(&ec,0,sizeof(ec));set_name(&q);
  ec.cmd=ETHTOOL_GSET;ep=&ec;memcpy(q.u.raw,&ep,sizeof(ep));
  long rc=sc3(SYS_ioctl,ctl,SIOCETHTOOL,(long)&q);
  *speed=(unsigned long)ec.speed|((unsigned long)ec.speed_hi<<16);
  *duplex=ec.duplex;
  return rc;
}
static void signal_tohost_pass(void){
  int fd=sc4(SYS_openat,AT_FDCWD,(long)"/dev/mem",O_RDWR,0);
  unsigned long one=1;
  if(fd>=0){
    long rc=sc4(SYS_pwrite64,fd,(long)&one,sizeof(one),0x807ff000);
    line("NETPROBE_TOHOST_WRITE_RC ",rc);
    sc1(SYS_close,fd);
  } else line("NETPROBE_TOHOST_OPEN_RC ",(unsigned long)fd);
}
static void poweroff(void){sc4(SYS_reboot,0xfee1dead,672274793,0x4321fedc,0);for(;;)msleep(1000);}

void _start(void){
  /* /dev/console is the proven-reliable output path (kernel printks reach
   * the harness UART through it). Prefer it; also probe ttyS0 in parallel
   * but do not trust it as the primary channel. */
  memfd=sc4(SYS_openat,AT_FDCWD,(long)"/dev/kmsg",O_WRONLY,0);
  int cfd=sc4(SYS_openat,AT_FDCWD,(long)"/dev/console",O_WRONLY|O_NONBLOCK,0);
  outfd=cfd;
  int tfd=sc4(SYS_openat,AT_FDCWD,(long)"/dev/ttyS0",O_WRONLY|O_NONBLOCK,0);
  out("NETPROBE_STATIC_NET_INIT\n");
  line("NETPROBE_STATIC_CONSOLE_FD ",cfd);
  line("NETPROBE_STATIC_TTY_FD ",tfd);
  long mnt=sc6(SYS_mount,(long)"proc",(long)"/proc",(long)"proc",0,0,0);
  line("NETPROBE_MOUNT_PROC_RC ",mnt);
  int ctl=sc3(SYS_socket,AF_INET,SOCK_DGRAM,0);
  line("NETPROBE_CONTROL_SOCKET ",ctl);
  struct ifreq q;memset(&q,0,sizeof(q));set_name(&q);
  q.u.addr.family=AF_INET;q.u.addr.port=0;q.u.addr.addr=0x0f02000a;
  long rc=ctl>=0?sc3(SYS_ioctl,ctl,SIOCSIFADDR,(long)&q):-1;
  line("NETPROBE_SET_ADDR_RC ",rc);
  /* Read the device MAC for diagnosis (sa_data starts at raw[2]). With the
   * corrected config octet order the RTL exposes 02:00:00:00:00:01, which is
   * a valid locally-administered unicast address, so no override is needed
   * and a clean SIOCSIFFLAGS proves Linux accepts the device MAC. If the
   * address is still invalid (multicast bit set or all zeros) the probe
   * falls back to the override so the packet datapath can still be exercised,
   * and NETPROBE_DEVMAC_VALID stays 0 as witness of the defect. */
  memset(&q.u,0,sizeof(q.u));
  rc=ctl>=0?sc3(SYS_ioctl,ctl,SIOCGIFHWADDR,(long)&q):-1;
  line("NETPROBE_GET_HWADDR_RC ",rc);
  line("NETPROBE_MAC012 ",((unsigned long)(unsigned char)q.u.raw[2]<<16)|((unsigned long)(unsigned char)q.u.raw[3]<<8)|(unsigned char)q.u.raw[4]);
  line("NETPROBE_MAC345 ",((unsigned long)(unsigned char)q.u.raw[5]<<16)|((unsigned long)(unsigned char)q.u.raw[6]<<8)|(unsigned char)q.u.raw[7]);
  {
    int mczero=1,i;
    for(i=2;i<8;i++) if(q.u.raw[i]) mczero=0;
    int macok=!mczero && !(q.u.raw[2]&1);
    line("NETPROBE_DEVMAC_VALID ",macok);
    if(!macok){
      memset(&q.u,0,sizeof(q.u));
      q.u.raw[0]=1;q.u.raw[2]=2;q.u.raw[7]=1;
      rc=ctl>=0?sc3(SYS_ioctl,ctl,SIOCSIFHWADDR,(long)&q):-1;
      line("NETPROBE_SET_HWADDR_RC ",rc);
    }
  }
  memset(&q.u,0,sizeof(q.u));q.u.flags=IFF_UP;
  rc=ctl>=0?sc3(SYS_ioctl,ctl,SIOCSIFFLAGS,(long)&q):-1;
  line("NETPROBE_SET_FLAGS_RC ",rc);
  unsigned long link_speed=0,link_duplex=0;
  long lrc=ctl>=0?get_link_settings(ctl,&link_speed,&link_duplex):-1;
  line("NETPROBE_GET_LINK_RC ",lrc);
  line("NETPROBE_LINK_SPEED ",link_speed);
  line("NETPROBE_LINK_DUPLEX ",link_duplex);
  int speedok=(lrc==0&&link_speed==1000&&link_duplex==DUPLEX_FULL);
  line("NETPROBE_SPEED1000_PASS ",speedok);
#ifndef NETPROBE_REQUIRE_SPEED1000
#define NETPROBE_REQUIRE_SPEED1000 0
#endif
  unsigned long rx0=0,tx0=0,rx1=0,tx1=0;
  int ok=counters(&rx0,&tx0);
  line("NETPROBE_COUNTERS0_RC ",ok);
  struct sockaddr_in dst;memset(&dst,0,sizeof(dst));
  dst.family=AF_INET;dst.port=0x0d05;dst.addr=0x0202000a;
  int s=sc3(SYS_socket,AF_INET,SOCK_DGRAM,IPPROTO_UDP);
  line("NETPROBE_UDP_SOCKET ",s);
  const char payload='x';
  long sent=-1;
  if(s>=0)sent=sc6(SYS_sendto,s,(long)&payload,1,0,(long)&dst,sizeof(dst));
  line("NETPROBE_SENDTO_RC ",sent);
  msleep(20);
  ok=counters(&rx1,&tx1);
  line("NETPROBE_COUNTERS1_RC ",ok);
  line("NETPROBE_RX0 ",rx0);line("NETPROBE_RX1 ",rx1);
  line("NETPROBE_TX0 ",tx0);line("NETPROBE_TX1 ",tx1);
  /* The tohost write terminates the RTL simulation almost immediately, so
   * the final markers must drain through the deferred printk path first:
   * sleep to hand the CPU to the printk kthread, then re-emit the verdict
   * lines, sleep again, and only then signal. Even if one copy is lost the
   * other is captured. */
  if(ok==0&&rx1>rx0&&tx1>tx0&&(!NETPROBE_REQUIRE_SPEED1000||speedok)){
    out("NETPROBE_PACKET_PASS\n");
    msleep(100);
    line("NETPROBE_RX0 ",rx0);line("NETPROBE_RX1 ",rx1);
    line("NETPROBE_TX0 ",tx0);line("NETPROBE_TX1 ",tx1);
    out("NETPROBE_PACKET_PASS\n");
    msleep(100);
    signal_tohost_pass();
    msleep(100);
  }else{
    out("NETPROBE_PACKET_FAIL counters_not_increasing\n");
    msleep(100);
    line("NETPROBE_RX0 ",rx0);line("NETPROBE_RX1 ",rx1);
    line("NETPROBE_TX0 ",tx0);line("NETPROBE_TX1 ",tx1);
    out("NETPROBE_PACKET_FAIL counters_not_increasing\n");
    msleep(100);
  }
  out("NETPROBE_DONE\n");
  if(ctl>=0)sc1(SYS_close,ctl);if(s>=0)sc1(SYS_close,s);
  poweroff();
}
