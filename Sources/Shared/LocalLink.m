//  LocalLink.m
//  BSD ソケットで書いてある。Network.framework
//  だと拡張側の制約が読みにくいので、
//  拒否が出たときにどのシステムコールかがそのまま分かる形にした。

#import "LocalLink.h"
#import "ETLinkCodec.h"
#import <Network/Network.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <mach/mach.h>
#import <math.h>
#import <net/if.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <os/log.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdio.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/un.h>
#import <time.h>
#import <unistd.h>


static os_log_t ETLinkLog(void) {
  static os_log_t l;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    l = os_log_create("cz.lubos.mypeq", "link");
  });
  return l;
}

bool ETLinkCopyLocalLANIPv4(char *outBuf, size_t bufLen) {
  if (!outBuf || bufLen < INET_ADDRSTRLEN)
    return false;
  outBuf[0] = '\0';

  struct ifaddrs *ifap = NULL;
  if (getifaddrs(&ifap) != 0 || !ifap)
    return false;

  char best[INET_ADDRSTRLEN] = {0};
  int bestPriority = 0;

  for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
    if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET)
      continue;
    if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK))
      continue;
    if (!ifa->ifa_name)
      continue;

    const char *name = ifa->ifa_name;
    if (strncmp(name, "pdp_ip", 6) == 0 || strncmp(name, "utun", 4) == 0 ||
        strncmp(name, "ipsec", 5) == 0 || strncmp(name, "ppp", 3) == 0)
      continue;

    const struct sockaddr_in *sin = (const struct sockaddr_in *)ifa->ifa_addr;
    uint32_t hostOrder = ntohl(sin->sin_addr.s_addr);
    if (hostOrder == 0)
      continue;
    if ((hostOrder >> 24) == 127)
      continue;
    if ((hostOrder >> 16) == 0xA9FE) // 169.254.0.0/16 link-local
      continue;
    if ((hostOrder >> 28) >= 0xE) // multicast/reserved
      continue;

    int priority = 1;
    if (strcmp(name, "en0") == 0) {
      priority = 3;
    } else if (strncmp(name, "en", 2) == 0 || strncmp(name, "bridge", 6) == 0) {
      priority = 2;
    }

    if (priority > bestPriority) {
      char tmp[INET_ADDRSTRLEN] = {0};
      if (inet_ntop(AF_INET, &sin->sin_addr, tmp, sizeof(tmp)) != NULL) {
        strlcpy(best, tmp, sizeof(best));
        bestPriority = priority;
      }
    }
  }

  freeifaddrs(ifap);
  if (bestPriority > 0) {
    strlcpy(outBuf, best, bufLen);
    return true;
  }
  return false;
}

bool ETLinkCopyActiveSelfIPv4(char *outBuf, size_t bufLen, bool *outIsLAN) {
  if (outIsLAN)
    *outIsLAN = false;
  if (!outBuf || bufLen < INET_ADDRSTRLEN)
    return false;
  outBuf[0] = '\0';

  if (ETLinkCopyLocalLANIPv4(outBuf, bufLen)) {
    if (outIsLAN)
      *outIsLAN = true;
    return true;
  }

  struct ifaddrs *ifap = NULL;
  if (getifaddrs(&ifap) != 0 || !ifap)
    return false;

  char best[INET_ADDRSTRLEN] = {0};
  for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
    if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET)
      continue;
    if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK))
      continue;
    if (!ifa->ifa_name)
      continue;
    const char *name = ifa->ifa_name;
    if (strncmp(name, "utun", 4) == 0 || strncmp(name, "ipsec", 5) == 0 ||
        strncmp(name, "ppp", 3) == 0)
      continue;

    const struct sockaddr_in *sin = (const struct sockaddr_in *)ifa->ifa_addr;
    uint32_t hostOrder = ntohl(sin->sin_addr.s_addr);
    if (hostOrder == 0 || (hostOrder >> 24) == 127 ||
        (hostOrder >> 16) == 0xA9FE || (hostOrder >> 28) >= 0xE)
      continue;

    if (inet_ntop(AF_INET, &sin->sin_addr, best, sizeof(best)) != NULL) {
      break;
    }
  }
  freeifaddrs(ifap);
  if (best[0] != '\0') {
    strlcpy(outBuf, best, bufLen);
    return true;
  }
  return false;
}

bool ETLinkCopyUnixSocketPath(char *outBuf, size_t bufLen) {
  if (!outBuf || bufLen == 0)
    return false;
  outBuf[0] = '\0';

  NSURL *groupURL = [[NSFileManager defaultManager]
      containerURLForSecurityApplicationGroupIdentifier:@ET_APP_GROUP_ID];
  if (!groupURL)
    return false;
  NSURL *sockURL = [groupURL URLByAppendingPathComponent:@"l.s"];
  const char *fsPath = sockURL.fileSystemRepresentation;
  struct sockaddr_un dummy;
  if (!fsPath || fsPath[0] == '\0')
    return false;
  size_t len = strlen(fsPath);
  if (len >= sizeof(dummy.sun_path) || len >= bufLen)
    return false;
  strlcpy(outBuf, fsPath, bufLen);
  return true;
}

void ETLinkCopyInterfaceSummary(char *outBuf, size_t bufLen) {
  if (!outBuf || bufLen == 0)
    return;
  outBuf[0] = '\0';

  struct ifaddrs *ifap = NULL;
  if (getifaddrs(&ifap) != 0 || !ifap) {
    strlcpy(outBuf, "ifaddrs-fail", bufLen);
    return;
  }

  for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
    if (!ifa->ifa_addr || !(ifa->ifa_flags & IFF_UP) || !ifa->ifa_name)
      continue;
    if (ifa->ifa_addr->sa_family == AF_INET) {
      const struct sockaddr_in *sin = (const struct sockaddr_in *)ifa->ifa_addr;
      char ipStr[INET_ADDRSTRLEN] = {0};
      if (!inet_ntop(AF_INET, &sin->sin_addr, ipStr, sizeof(ipStr)))
        continue;
      char entry[80];
      snprintf(entry, sizeof(entry), "%s=%s", ifa->ifa_name, ipStr);
      if (outBuf[0] != '\0')
        strlcat(outBuf, ",", bufLen);
      strlcat(outBuf, entry, bufLen);
    } else if (ifa->ifa_addr->sa_family == AF_INET6 &&
               !(ifa->ifa_flags & IFF_LOOPBACK)) {
      const char *name = ifa->ifa_name;
      if (strncmp(name, "awdl", 4) != 0 && strncmp(name, "en", 2) != 0 &&
          strncmp(name, "llw", 3) != 0 && strncmp(name, "bridge", 6) != 0)
        continue;
      const struct sockaddr_in6 *sin6 =
          (const struct sockaddr_in6 *)ifa->ifa_addr;
      if (!IN6_IS_ADDR_LINKLOCAL(&sin6->sin6_addr))
        continue;
      struct in6_addr clean = sin6->sin6_addr;
      clean.s6_addr[2] = 0;
      clean.s6_addr[3] = 0;
      char ip6[INET6_ADDRSTRLEN] = {0};
      if (!inet_ntop(AF_INET6, &clean, ip6, sizeof(ip6)))
        continue;
      char entry[96];
      snprintf(entry, sizeof(entry), "%s=%s%%%s", name, ip6, name);
      if (outBuf[0] != '\0')
        strlcat(outBuf, ",", bufLen);
      strlcat(outBuf, entry, bufLen);
    }
  }
  freeifaddrs(ifap);
  if (outBuf[0] == '\0') {
    strlcpy(outBuf, "none", bufLen);
  }
}

static BOOL ETIsOwnLocalAddress(const struct sockaddr *sa) {
  if (!sa)
    return NO;
  if (sa->sa_family == AF_UNIX)
    return YES;

  if (sa->sa_family == AF_INET) {
    uint32_t addr = ((const struct sockaddr_in *)sa)->sin_addr.s_addr;
    if ((ntohl(addr) >> 24) == 127)
      return YES;

    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap)
      return NO;
    BOOL matched = NO;
    for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
      if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET)
        continue;
      if (!(ifa->ifa_flags & IFF_UP))
        continue;
      if (((const struct sockaddr_in *)ifa->ifa_addr)->sin_addr.s_addr == addr) {
        matched = YES;
        break;
      }
    }
    freeifaddrs(ifap);
    return matched;
  }

  if (sa->sa_family == AF_INET6) {
    const struct in6_addr *a6 = &((const struct sockaddr_in6 *)sa)->sin6_addr;
    if (IN6_IS_ADDR_LOOPBACK(a6))
      return YES;
    if (IN6_IS_ADDR_V4MAPPED(a6)) {
      uint32_t v4 = 0;
      memcpy(&v4, &a6->s6_addr[12], sizeof(v4));
      if ((ntohl(v4) >> 24) == 127)
        return YES;
      struct ifaddrs *ifap = NULL;
      if (getifaddrs(&ifap) != 0 || !ifap)
        return NO;
      BOOL matched = NO;
      for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET)
          continue;
        if (!(ifa->ifa_flags & IFF_UP))
          continue;
        if (((const struct sockaddr_in *)ifa->ifa_addr)->sin_addr.s_addr == v4) {
          matched = YES;
          break;
        }
      }
      freeifaddrs(ifap);
      return matched;
    }

    struct in6_addr normTarget = *a6;
    if (IN6_IS_ADDR_LINKLOCAL(&normTarget)) {
      normTarget.s6_addr[2] = 0;
      normTarget.s6_addr[3] = 0;
    }

    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap)
      return NO;
    BOOL matched = NO;
    for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
      if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET6)
        continue;
      if (!(ifa->ifa_flags & IFF_UP))
        continue;
      const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)ifa->ifa_addr;
      struct in6_addr normIfa = sin6->sin6_addr;
      if (IN6_IS_ADDR_LINKLOCAL(&normIfa)) {
        normIfa.s6_addr[2] = 0;
        normIfa.s6_addr[3] = 0;
      }
      if (memcmp(&normIfa, &normTarget, sizeof(normTarget)) == 0) {
        matched = YES;
        break;
      }
    }
    freeifaddrs(ifap);
    return matched;
  }

  return NO;
}

static void ETFormatSockaddr(const struct sockaddr *sa, char *buf, size_t len) {
  if (!buf || len == 0)
    return;
  buf[0] = '\0';
  if (!sa) {
    strlcpy(buf, "?", len);
    return;
  }
  if (sa->sa_family == AF_INET) {
    const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
    if (!inet_ntop(AF_INET, &sin->sin_addr, buf, (socklen_t)len))
      strlcpy(buf, "v4?", len);
  } else if (sa->sa_family == AF_INET6) {
    const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
    if (!inet_ntop(AF_INET6, &sin6->sin6_addr, buf, (socklen_t)len))
      strlcpy(buf, "v6?", len);
  } else if (sa->sa_family == AF_UNIX) {
    strlcpy(buf, "unix:appgroup", len);
  } else {
    strlcpy(buf, "other", len);
  }
}

// ---- 線の形式 ----
//
// チャンクのヘッダ（マジック 8 + サンプル数 4）、送り手のリングからの組み立て、
// 受け手の再同期、溜まりの方針は ETLinkCodec.{h,c} にある。
// ここに残したのはソケット・dispatch source・スレッド・ログだけ。
// 形式を変えるときは ETLinkCodec.h の説明と Tests/Native/link を先に読むこと。

// ---- 送り手 ----

// 繋がっていないあいだの再試行の周期。
//
// **繋がっていないあいだに 2ms は要らない。**やることは connect の 1 回だけで、
// 相手が待ち受けを開いていなければ何度撃っても同じ結果しか返らない。
// 200ms は今までの間引き（2ms の 100 回に 1 回）と同じ 5 回/秒なので、
// 繋がるまでの時間は変わらない。変わるのは空振りの起床が 500 回/秒から
// 5 回/秒に減ることだけ。
//
// **繋がってからは周期で回さない。**前は 2ms のタイマー（leeway
// 0）で回していて、 送るものが無くても、相手が止まっていて send が EAGAIN
// しか返さなくても 500
// 回/秒起きていた。いまは音を積んだ瞬間（pushInterleaved）に 1 回起こし、
// 相手が読んでいないあいだは書き込み可能の通知（WRITE）だけを待つ。
// 粒は WriteMix の 1 回分そのもので、2ms のタイマーより粗くなる所は無い
// （タイマーは 0〜2ms の位相ぶん余計に待っていた）。
//
// 起こし方:
//   音のスレッド → semaphore_signal → 起こし役のスレッド（ETLinkKickThread）
//   → dispatch_source_merge_data（DATA_OR）→ _q の pump。
// 音のスレッドが撃つのは mach の semaphore_signal 1 回だけ。init で作った
// セマフォと、init で立てて semaphore_wait
// で寝かせてあるスレッドを起こすだけで、 スレッドの生成も確保も vm_map
// も無い。ソケットの状態は今までどおり _q だけが持つ （起こし役は merge
// するだけ）。音のスレッドからは「寝ていれば 1 回だけ」
// （_kickPending）なので、1 回の書き出しの間に何度積んでも signal は 1 回。
//
// 捨てた案:
//   - 音のスレッドから直に dispatch_source_merge_data: OR と lock-free な push
//   で
//     済むのは _q が起きているときだけ。pump は次の WriteMix より前に読み切って
//     寝るので、毎回 _q を root queue
//     へ積み直し、_dispatch_root_queue_poke_slow から
//     __workq_kernreturn(REQTHREADS) のシステムコールになる。暇な worker が
//     居なければ（IO が数秒止まって libdispatch が worker を畳んだあとの
//     StartIO） カーネルがその場でスレッドを作り、スタックを mach_vm_map
//     する。vm_map の
//     ロックを他のスレッドが持っていれば音のスレッドがそこで待つ。
//     （前の版はこれを採っていて、「寝ていれば 1 回だけ」は重複を減らすだけで、
//     毎回 1 回の起床は残っていた。）
//   - 音のスレッドからタイマーの suspend/resume:
//   回数の数え違いが即クラッシュになる。
//   - 音のスレッド側で最小間隔やフレーム数の閾値を置いて束ねる: 束ねたぶんだけ
//     遅れる。遅れは受け手の谷の深さにそのまま乗る。
// 起こし役を挟むぶん、届くのはスレッドの起床 1 回ぶん遅れる（数十 µs）。
// 狙いの溜まり 1024 フレーム（21ms）から見れば誤差。
//
// **戻すときはここ。**実機で HAL の overload や音切れが出たら、繋がっている側を
// 2ms・leeway 0 のタイマーへ戻す（_kickReady を false にすれば、retimePump が
// その周期を入れ、音のスレッドは signal を撃たない。セマフォかスレッドを
// 作れなかったとき、起こし役の wait が失敗したときも同じ形に落ちる）。
// 2ms の粒が受け手の谷の下限を決めていた経緯
// （ET_LINK_TARGET_FRAMES = 1024 は実機で詰めた値）は変えていない。
#define TX_WAIT_NS (80ull * NSEC_PER_MSEC)
#define TX_WAIT_LEEWAY_NS (20ull * NSEC_PER_MSEC)
#define TX_CONNECT_TIMEOUT_NS (250ull * NSEC_PER_MSEC)
// 768 stereo frames = 6156 B datagram (well under net.inet.udp.maxdgram = 9216).
#define ET_LINK_UDP_MAX_SAMPLES 1536u
// 起こし役が使えないときだけ使う、繋がっている側の周期（前の 2ms・leeway 0）。
#define TX_LIVE_NS (2ull * NSEC_PER_MSEC)
// 送り手のタイマーに入れてある周期。
typedef enum {
  ETLinkTimerWait, // 繋がっていない: 80ms で非ブロッキング接続の進行と再試行を見る
  ETLinkTimerOff,  // 繋がっている: 止める（起こすのは音を積んだときと WRITE）
  ETLinkTimerLive, // 繋がっているが起こし役が居ない: 前の 2ms
} ETLinkTimerMode;

typedef struct {
  BOOL useNW;
  int family;
  uint16_t port;
  BOOL includeP2P;
  char host[INET6_ADDRSTRLEN + IFNAMSIZ + 2];
} ETConnectCandidate;

@implementation ETLinkSender {
  int _fd;
  int _connectingFd;
  dispatch_queue_t _q;
  dispatch_source_t _timer;
  float *_ring;
  _Atomic uint64_t _w;
  uint64_t _r;
  BOOL _running;
  // 送信中のチャンク。_txOff はサンプルではなくバイト位置。
  uint8_t *_txBuf;
  size_t _txLen;
  size_t _txOff;
  uint32_t _txSamples;
  // いまタイマーに入れてある周期。同じ値の set_timer を毎回撃たないための札。
  ETLinkTimerMode _timerMode;

  // 起こし役のスレッドから _q を起こす口。**cancel も release もしない。**
  // stop のあとも起こし役が merge しにくるかもしれないので、
  // gHandlerPtr（EffeTuneDriver.m）と同じく、解放して消える経路そのものを無くす。
  dispatch_source_t _kick;
  // 音のスレッドが signal し、起こし役が wait するセマフォ。**destroy
  // しない。** 両方とも init で作り、gLinkSender を出す前に揃える。 _kickReady
  // が false（作れなかった・起こし役が抜けた）なら音のスレッドは撃たず、
  // 繋がっている側は 2ms のタイマーで回る（上の「戻すときはここ」）。
  semaphore_t _kickSem;
  _Atomic bool _kickReady;
  // true のあいだは音のスレッドから起こさない。起こしたあと pump が読み位置を
  // 見るまでと、送れずに書き込み可能を待っているあいだ。
  _Atomic bool _kickPending;
  // 繋がっているか（音のスレッドと reportStatus が読む。ソケット状態は _q の持ち物）。
  _Atomic bool _live;
  // 送れなかったとき、書き込み可能になるのを待つ通知。
  // 繋がった fd ごとに作り、fd を閉じるのはこの cancel handler だけ。
  dispatch_source_t _writable;
  BOOL _writableArmed;

  // Network.framework (nw_connection_t) + 非ブロッキング BSD 接続管理（すべて _q 上のみ）。
  nw_connection_t _nwConn;
  BOOL _nwReady;
  BOOL _nwSendInFlight;
  nw_connection_t _connectingNW;
  dispatch_source_t _connectingSrc;
  uint64_t _connectStartedNs;
  uint32_t _attemptIndex;

  // One-way UDP loopback fallback (SOCK_DGRAM -> 127.0.0.1:47102) when TCP 3-way handshake is blocked.
  int _udpFd;
  BOOL _udpActive;
  BOOL _udpLoggedOK;
  BOOL _udpLoggedErr;
  uint8_t *_udpTxBuf;
  BOOL _unixDenied;
}

// 音のスレッドの入口（ETLinkSenderPushInterleaved）が引く。
// 送り手はプロセスに 1 つで解放されないので、ARC の外の弱い参照で足りる。
static __unsafe_unretained ETLinkSender *gLinkSender;

+ (ETLinkSender *)shared {
  static ETLinkSender *s;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    s = [[ETLinkSender alloc] init];
    gLinkSender = s;
  });
  return s;
}

- (instancetype)init {
  if ((self = [super init])) {
    _fd = -1;
    _connectingFd = -1;
    _udpFd = -1;
    _q =
        dispatch_queue_create("cz.lubos.mypeq.link.send", DISPATCH_QUEUE_SERIAL);
    _ring = calloc(ET_LINK_SEND_RING_SAMPLES, sizeof(float));
    // malloc 由来なので先頭は 16 バイト境界。ヘッダ 12 の直後の float 配列も 4
    // で揃う。
    _txBuf = calloc(1, ET_LINK_CHUNK_BYTES);
    _udpTxBuf = calloc(1, ET_LINK_CHUNK_BYTES);
    _kick = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, _q);
    __weak typeof(self) weak = self;
    dispatch_source_set_event_handler(_kick, ^{
      [weak pump];
    });
    dispatch_resume(_kick);
    if (![self startKickThread]) {
      os_log_error(ETLinkLog(),
                   "ET 起こし役を作れない 繋がっている側は 2ms で回す");
    }
  }
  return self;
}

/// 起こし役のスレッド。音のスレッドの signal を待って _q を起こすだけ。
/// 送り手はプロセスに 1 つで解放されないので、arg は ARC の外で受ける。
static void *ETLinkKickThread(void *arg) {
  pthread_setname_np("cz.lubos.mypeq.link.kick");
  __unsafe_unretained ETLinkSender *s = (__bridge ETLinkSender *)arg;
  semaphore_t sem = s->_kickSem;
  // _kick は解放しない（init の決まり）ので、ARC の外で持って足りる。
  __unsafe_unretained dispatch_source_t kick = s->_kick;
  for (;;) {
    kern_return_t kr = semaphore_wait(sem);
    if (kr == KERN_SUCCESS) {
      dispatch_source_merge_data(kick, 1);
    } else if (kr != KERN_ABORTED) {
      // 起きないはず（セマフォは destroy しない）。ここで回り続けると、
      // 止まっているあいだも空回りする。起こし役をやめて、作れなかったときと
      // 同じ 2ms のタイマーへ落とす。最後に 1 回起こして retimePump を通す。
      os_log_error(ETLinkLog(),
                   "ET 起こし役 semaphore_wait 失敗 kr=%d 2ms へ戻す", kr);
      atomic_store_explicit(&s->_kickReady, false, memory_order_release);
      dispatch_source_merge_data(kick, 1);
      return NULL;
    }
  }
}

/// 起こし役のセマフォとスレッドを作る。init
/// からだけ呼ぶ（音のスレッドではない）。
- (BOOL)startKickThread {
  if (semaphore_create(mach_task_self(), &_kickSem, SYNC_POLICY_FIFO, 0) !=
      KERN_SUCCESS) {
    _kickSem = MACH_PORT_NULL;
    return NO;
  }
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  // 音を積んだ瞬間に起きて merge するだけなので、待たされないよう上の段で回す。
  pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
  // 立てる前に true にする。起こし役が抜けるときの false を後から潰さないため。
  atomic_store_explicit(&_kickReady, true, memory_order_relaxed);
  pthread_t th;
  int rc = pthread_create(&th, &attr, ETLinkKickThread, (__bridge void *)self);
  pthread_attr_destroy(&attr);
  // 作れなかったときのセマフォは捨てない（誰も signal しないので害が無く、
  // destroy しない決まりを崩さない）。
  if (rc != 0)
    atomic_store_explicit(&_kickReady, false, memory_order_relaxed);
  return rc == 0;
}

- (BOOL)connected {
  return atomic_load_explicit(&_live, memory_order_acquire);
}

- (BOOL)isConnectedOnQueue {
  return (_fd >= 0 || (_nwReady && _nwConn != nil));
}

- (void)start {
  __weak typeof(self) weak = self;
  dispatch_async(_q, ^{
    [weak startOnQueue];
  });
}

- (void)startOnQueue {
  if (_running)
    return;
  _running = YES;
  _r = atomic_load(&_w);
  _txLen = _txOff = 0;
  _txSamples = 0;
  // 毎回 0 から数える。累計のままだと、今回何も送っていなくても
  // 「送信=188万」のように見えて、ログで判断を誤る。
  _sentFrames = 0;
  _pumpCount = 0;
  _sendCalls = 0;
  _attemptIndex = 0;
  _unixDenied = NO;
  _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
  // **まだ繋がっていないので遅い側から始める。**
  // DISPATCH_TIME_NOW から始めるので、**最初の 1 回は必ずすぐ撃つ**。
  // 繋がった時点で pump が下の retimePump を呼び、タイマーを止める
  // （以降は音を積んだ瞬間に起こす）。
  _timerMode = ETLinkTimerWait;
  dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, TX_WAIT_NS,
                            TX_WAIT_LEEWAY_NS);
  __weak typeof(self) weak = self;
  dispatch_source_set_event_handler(_timer, ^{
    [weak pump];
  });
  dispatch_resume(_timer);
  os_log_error(ETLinkLog(), "ET sender started");
}

/// いまの接続の状態に合う周期をタイマーへ入れ直す。**同じなら何もしない。**
/// 繋がっているあいだはタイマーを止める（起こすのは pushInterleaved と
/// WRITE）。 起こし役を作れなかったときだけ、繋がっている側も 2ms で回す。
/// 呼ぶのは _q の上（pump の中）だけ。
- (void)retimePump {
  BOOL conn = [self isConnectedOnQueue];
  ETLinkTimerMode mode =
      (!conn) ? ETLinkTimerWait
      : atomic_load_explicit(&_kickReady, memory_order_acquire)
          ? ETLinkTimerOff
          : ETLinkTimerLive;
  if (mode == _timerMode)
    return;
  dispatch_source_t t = _timer;
  if (!t)
    return;
  _timerMode = mode;
  if (mode == ETLinkTimerLive) {
    // 起こし役が居ない。音のスレッドは起こさないので、前の 2ms で回す。
    dispatch_source_set_timer(
        t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)TX_LIVE_NS), TX_LIVE_NS,
        0);
  } else if (mode == ETLinkTimerOff) {
    dispatch_source_set_timer(t, DISPATCH_TIME_FOREVER, TX_WAIT_NS, 0);
  } else {
    dispatch_source_set_timer(
        t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)TX_WAIT_NS), TX_WAIT_NS,
        TX_WAIT_LEEWAY_NS);
  }
}

- (void)stop {
  // 音のスレッドがこれ以上起こさないように、まず落とす。
  atomic_store_explicit(&_live, false, memory_order_release);
  __weak typeof(self) weak = self;
  dispatch_async(_q, ^{
    [weak stopOnQueue];
  });
}

- (void)closeUdpOnQueue {
  if (_udpFd >= 0) {
    close(_udpFd);
    _udpFd = -1;
  }
  _udpActive = NO;
  _udpLoggedOK = NO;
  _udpLoggedErr = NO;
}

- (void)ensureUdpActiveOnQueue {
  if (!_running || [self isConnectedOnQueue] || (_udpActive && _udpFd >= 0))
    return;
  int fd = socket(AF_INET, SOCK_DGRAM, 0);
  if (fd < 0) {
    static int udpSockErr = 0;
    if (udpSockErr++ < 10) {
      os_log_error(ETLinkLog(), "ET UDP socket failed errno=%d", errno);
    }
    return;
  }
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  int sndbuf = 262144;
  setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl >= 0) {
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
  }
  _udpFd = fd;
  _udpActive = YES;
  _udpLoggedOK = NO;
  _udpLoggedErr = NO;
  _r = atomic_load(&_w);
  atomic_store_explicit(&_kickPending, false, memory_order_release);
  atomic_store_explicit(&_live, true, memory_order_release);
  os_log_error(ETLinkLog(), "ET UDP fallback armed -> 127.0.0.1:%d",
               ET_LINK_PORT);
}

- (void)pumpUdpOnQueue {
  if (!_udpActive || _udpFd < 0 || [self isConnectedOnQueue] || !_udpTxBuf)
    return;
  uint64_t w = atomic_load_explicit(&_w, memory_order_acquire);
  uint64_t r = _r;
  if (w <= r)
    return;
  if ((w - r) > ET_LINK_SEND_RING_SAMPLES) {
    r = w - ET_LINK_SEND_RING_SAMPLES;
  }

  struct sockaddr_in dst;
  memset(&dst, 0, sizeof(dst));
  dst.sin_family = AF_INET;
  dst.sin_port = htons(ET_LINK_PORT);
  inet_pton(AF_INET, ET_LINK_HOST, &dst.sin_addr);

  for (int pass = 0; pass < 16 && w > r; pass++) {
    uint64_t avail = w - r;
    uint32_t n = (uint32_t)(avail < ET_LINK_UDP_MAX_SAMPLES
                                ? avail
                                : ET_LINK_UDP_MAX_SAMPLES);
    n &= ~1u;
    if (n == 0)
      break;

    uint64_t magic = ET_LINK_MAGIC;
    uint32_t count = n;
    memcpy(_udpTxBuf, &magic, sizeof(magic));
    memcpy(_udpTxBuf + 8, &count, sizeof(count));
    uint8_t *payload = _udpTxBuf + ET_LINK_HDR_BYTES;
    uint64_t at = r % ET_LINK_SEND_RING_SAMPLES;
    for (uint32_t i = 0; i < n; i++) {
      memcpy(payload + (size_t)i * sizeof(float), &_ring[at], sizeof(float));
      if (++at == ET_LINK_SEND_RING_SAMPLES)
        at = 0;
    }
    size_t totalBytes = ET_LINK_HDR_BYTES + (size_t)n * sizeof(float);
    ssize_t sent = sendto(_udpFd, _udpTxBuf, totalBytes, 0,
                          (struct sockaddr *)&dst, sizeof(dst));
    if (sent > 0) {
      r += n;
      _sendCalls++;
      _sentFrames += n / 2;
      if (!_udpLoggedOK) {
        _udpLoggedOK = YES;
        os_log_error(ETLinkLog(), "ET UDP send OK bytes=%zd port=%d", sent,
                     ET_LINK_PORT);
      }
    } else {
      int e = errno;
      if (!_udpLoggedErr) {
        _udpLoggedErr = YES;
        os_log_error(ETLinkLog(), "ET UDP send failed errno=%d", e);
      }
      break;
    }
  }
  _r = r;
}

- (void)stopOnQueue {
  _running = NO;
  if (_timer) {
    dispatch_source_cancel(_timer);
    _timer = nil;
  }
  [self closeUdpOnQueue];
  [self dropConnection];
  os_log(ETLinkLog(), "sender 停止 sent=%llu", (unsigned long long)_sentFrames);
}

- (void)cancelPendingAttempt {
  if (_connectingNW) {
    nw_connection_t c = _connectingNW;
    _connectingNW = nil;
    nw_connection_cancel(c);
  }
  if (_connectingSrc) {
    dispatch_source_t src = _connectingSrc;
    _connectingSrc = nil;
    _connectingFd = -1;
    dispatch_source_cancel(src);
  }
  _connectStartedNs = 0;
}

/// 接続を捨てて、150ms 間隔の再試行へ戻る。呼ぶのは _q の上だけ。
/// fd は _writable の cancel handler が閉じる（ここでは閉じない）。
/// 監視中の fd を先に閉じると未定義で、cancel handler は libdispatch が
/// 登録を外したあとに呼ばれる。_fd は先に -1 にするので isConnectedOnQueue はすぐ false
/// になる。
- (void)dropConnection {
  atomic_store_explicit(&_live, false, memory_order_release);
  [self closeUdpOnQueue];
  [self cancelPendingAttempt];
  if (_nwConn) {
    nw_connection_t c = _nwConn;
    _nwConn = nil;
    _nwReady = NO;
    _nwSendInFlight = NO;
    nw_connection_cancel(c);
  }
  if (_writable) {
    dispatch_source_cancel(_writable);
    // 一度も resume していない（または suspend 中の）source は
    // cancel handler が呼ばれない。ここで起こして呼ばせる。
    if (!_writableArmed)
      dispatch_resume(_writable);
    _writable = nil;
    _writableArmed = NO;
  }
  _fd = -1;
  _txLen = _txOff = 0;
  _txSamples = 0;
  [self retimePump];
}

- (void)pushInterleaved:(const float *)samples
                 frames:(uint32_t)frames
               channels:(uint32_t)channels {
  ETLinkSenderPushInterleaved(samples, frames, channels);
}

/// 音のスレッドの入口。objc_msgSend も ARC も libdispatch も通らない
/// （IR を見て 0 個を確かめること）。
/// 積んだあと、送り手が寝ていれば 1 回だけ起こし役へ signal する。
/// **順序が肝。**積む（_w の release）→ _kickPending の交換。pump は先に
/// _kickPending を false にしてから _w を読むので、ここが「すでに起こした」と
/// 見たなら、その pump は後から _w を読んでこの積みも見る。
/// 起こし役が数え残した signal は次の wait をすぐ返すだけで、pump が 1
/// 回空振りする。
void ETLinkSenderPushInterleaved(const float *samples, uint32_t frames,
                                 uint32_t channels) {
  __unsafe_unretained ETLinkSender *s = gLinkSender;
  if (!s || !samples || frames == 0)
    return;
  uint64_t w = atomic_load_explicit(&s->_w, memory_order_relaxed);
  w = ETLinkRingPush(s->_ring, ET_LINK_SEND_RING_SAMPLES, w, samples, frames,
                     channels);
  atomic_store_explicit(&s->_w, w, memory_order_release);
  if (atomic_load_explicit(&s->_kickReady, memory_order_relaxed) &&
      atomic_load_explicit(&s->_live, memory_order_relaxed) &&
      !atomic_exchange_explicit(&s->_kickPending, true, memory_order_acq_rel)) {
    semaphore_signal(s->_kickSem);
  }
}

- (void)promoteConnectedSocket:(int)fd
                          host:(const char *)hostStr
                          port:(uint16_t)port {
  if (!_running || [self isConnectedOnQueue]) {
    close(fd);
    return;
  }
  [self closeUdpOnQueue];
  _fd = fd;
  // 書き込み可能を待つ通知。ここでは作るだけで、送れなくなったとき
  // （armWritable）に初めて resume する。
  // 以降 fd を閉じるのはこの cancel handler だけ（fd は値で捕まえる）。
  _writable =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)fd, 0, _q);
  __weak typeof(self) weak = self;
  dispatch_source_set_event_handler(_writable, ^{
    [weak writableFired];
  });
  dispatch_source_set_cancel_handler(_writable, ^{
    close(fd);
  });
  _writableArmed = NO;
  _r = atomic_load(&_w); // 繋がった時点から送る
  // 前の接続で送り残したチャンクの途中から流すと、新しいストリームの先頭が
  // ヘッダにならない。持ち越しはここで捨てる。
  _txLen = _txOff = 0;
  _txSamples = 0;
  atomic_store_explicit(&_kickPending, false, memory_order_release);
  atomic_store_explicit(&_live, true, memory_order_release);
  os_log_error(ETLinkLog(), "ET connect OK (BSD) host=%{public}s port=%u",
               hostStr ? hostStr : "?", (unsigned)port);
  [self retimePump];
  [self pump];
}

- (BOOL)tryUnixConnectImmediate {
  if (_unixDenied || !_running || [self isConnectedOnQueue])
    return NO;

  char unixPath[256] = {0};
  if (!ETLinkCopyUnixSocketPath(unixPath, sizeof(unixPath))) {
    _unixDenied = YES;
    os_log_error(ETLinkLog(), "ET UNIX path unavailable");
    return NO;
  }

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    int e = errno;
    os_log_error(ETLinkLog(), "ET UNIX socket failed errno=%d", e);
    if (e == EPERM || e == EACCES)
      _unixDenied = YES;
    return NO;
  }

  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  int sndbuf = 262144;
  setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl >= 0) {
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
  }

  struct sockaddr_un sun;
  memset(&sun, 0, sizeof(sun));
  sun.sun_family = AF_UNIX;
  strlcpy(sun.sun_path, unixPath, sizeof(sun.sun_path));
  sun.sun_len = (uint8_t)sizeof(sun);

  if (connect(fd, (struct sockaddr *)&sun, (socklen_t)sizeof(sun)) == 0) {
    [self cancelPendingAttempt];
    [self promoteConnectedSocket:fd host:"unix:appgroup" port:0];
    return YES;
  }

  int e = errno;
  close(fd);
  static int unixErrLogged = 0;
  if (unixErrLogged++ < 5) {
    os_log_error(ETLinkLog(), "ET UNIX connect failed errno=%d", e);
  }
  if (e == EPERM || e == EACCES) {
    _unixDenied = YES;
  }
  return NO;
}

- (void)startNWAttemptWithCandidate:(const ETConnectCandidate *)cand
                                now:(uint64_t)now {
  char portStr[16];
  snprintf(portStr, sizeof(portStr), "%u", (unsigned)cand->port);
  nw_endpoint_t ep = nw_endpoint_create_host(cand->host, portStr);
  nw_parameters_t params = nw_parameters_create_secure_tcp(
      NW_PARAMETERS_DISABLE_PROTOCOL, ^(nw_protocol_options_t tcp_opts) {
        nw_tcp_options_set_no_delay(tcp_opts, true);
      });
  if (cand->includeP2P) {
    nw_parameters_set_include_peer_to_peer(params, true);
  }
  nw_connection_t conn = nw_connection_create(ep, params);
  if (!conn) {
    _attemptIndex++;
    return;
  }

  _connectingNW = conn;
  _connectStartedNs = now;
  uint16_t candPort = cand->port;
  NSString *hostObj = [NSString stringWithUTF8String:cand->host];
  nw_connection_set_queue(conn, _q);

  __weak typeof(self) weak = self;
  __weak nw_connection_t weakConn = conn;
  nw_connection_set_state_changed_handler(
      conn, ^(nw_connection_state_t state, nw_error_t _Nullable error) {
        ETLinkSender *s = weak;
        nw_connection_t c = weakConn;
        if (!s || !c)
          return;
        int errCode = error ? nw_error_get_error_code(error) : 0;

        if (c == s->_connectingNW) {
          switch (state) {
          case nw_connection_state_ready: {
            if (!s->_running || [s isConnectedOnQueue]) {
              s->_connectingNW = nil;
              nw_connection_cancel(c);
              return;
            }
            [s closeUdpOnQueue];
            s->_connectingNW = nil;
            s->_connectStartedNs = 0;
            s->_nwConn = c;
            s->_nwReady = YES;
            s->_nwSendInFlight = NO;
            s->_r = atomic_load(&s->_w);
            s->_txLen = s->_txOff = 0;
            s->_txSamples = 0;
            atomic_store_explicit(&s->_kickPending, false, memory_order_release);
            atomic_store_explicit(&s->_live, true, memory_order_release);
            os_log_error(ETLinkLog(),
                         "ET connect OK (NW) host=%{public}@ port=%u",
                         hostObj, (unsigned)candPort);
            [s retimePump];
            [s pump];
            break;
          }
          case nw_connection_state_waiting: {
            static int waitingLogged = 0;
            if (waitingLogged++ < 20) {
              nw_path_t path = nw_connection_copy_current_path(c);
              nw_path_status_t st =
                  path ? nw_path_get_status(path) : nw_path_status_invalid;
              nw_path_unsatisfied_reason_t reason =
                  path ? nw_path_get_unsatisfied_reason(path)
                       : nw_path_unsatisfied_reason_not_available;
              os_log_error(ETLinkLog(),
                           "ET connect waiting (NW) host=%{public}@ port=%u err=%d path=%d reason=%d",
                           hostObj, (unsigned)candPort, errCode, (int)st,
                           (int)reason);
            }
            break;
          }
          case nw_connection_state_failed: {
            static int failedLogged = 0;
            if (failedLogged++ < 20) {
              os_log_error(ETLinkLog(),
                           "ET connect failed (NW) host=%{public}@ port=%u err=%d",
                           hostObj, (unsigned)candPort, errCode);
            }
            s->_connectingNW = nil;
            s->_connectStartedNs = 0;
            s->_attemptIndex++;
            nw_connection_cancel(c);
            break;
          }
          case nw_connection_state_cancelled: {
            s->_connectingNW = nil;
            s->_connectStartedNs = 0;
            s->_attemptIndex++;
            break;
          }
          default:
            break;
          }
        } else if (c == s->_nwConn) {
          if (state == nw_connection_state_failed ||
              state == nw_connection_state_cancelled) {
            os_log_error(ETLinkLog(),
                         "ET NW disconnected host=%{public}@ port=%u err=%d",
                         hostObj, (unsigned)candPort, errCode);
            [s dropConnection];
          }
        }
      });

  nw_connection_start(conn);
}

- (void)startBSDAttemptWithCandidate:(const ETConnectCandidate *)cand
                                 now:(uint64_t)now {
  const char *hostStr = cand->host;
  uint16_t candPort = cand->port;
  int family = cand->family;
  int fd = socket(family, SOCK_STREAM, 0);
  if (fd < 0) {
    static int sockLogged = 0;
    if (sockLogged++ < 10)
      os_log_error(ETLinkLog(), "ET socket failed errno=%d", errno);
    _attemptIndex++;
    return;
  }
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

  int fl = fcntl(fd, F_GETFL, 0);
  if (fl >= 0) {
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
  }

  struct sockaddr_storage ss;
  socklen_t saLen = 0;
  memset(&ss, 0, sizeof(ss));
  if (family == AF_INET) {
    struct sockaddr_in *a4 = (struct sockaddr_in *)&ss;
    a4->sin_family = AF_INET;
    a4->sin_port = htons(candPort);
    if (inet_pton(AF_INET, hostStr, &a4->sin_addr) != 1) {
      close(fd);
      _attemptIndex++;
      return;
    }
    saLen = sizeof(*a4);
  } else {
    struct sockaddr_in6 *a6 = (struct sockaddr_in6 *)&ss;
    a6->sin6_family = AF_INET6;
    a6->sin6_port = htons(candPort);
    char clean6[INET6_ADDRSTRLEN + IFNAMSIZ + 2] = {0};
    strlcpy(clean6, hostStr, sizeof(clean6));
    char *pct = strchr(clean6, '%');
    if (pct) {
      *pct = '\0';
      a6->sin6_scope_id = if_nametoindex(pct + 1);
    }
    if (inet_pton(AF_INET6, clean6, &a6->sin6_addr) != 1) {
      close(fd);
      _attemptIndex++;
      return;
    }
    saLen = sizeof(*a6);
  }

  if (connect(fd, (struct sockaddr *)&ss, saLen) == 0) {
    [self promoteConnectedSocket:fd host:hostStr port:candPort];
    return;
  }

  int err = errno;
  if (err != EINPROGRESS) {
    static int immediateLogged = 0;
    if (immediateLogged++ < 20) {
      os_log_error(ETLinkLog(),
                   "ET connect failed immediate (BSD) host=%{public}s port=%u errno=%d",
                   hostStr, (unsigned)candPort, err);
    }
    close(fd);
    _attemptIndex++;
    return;
  }

  NSString *hostObj = [NSString stringWithUTF8String:hostStr];
  _connectingFd = fd;
  _connectStartedNs = now;
  __block BOOL promoteOnCancel = NO;
  dispatch_source_t src =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)fd, 0, _q);
  _connectingSrc = src;

  __weak typeof(self) weak = self;
  __weak dispatch_source_t weakSrc = src;
  dispatch_source_set_event_handler(src, ^{
    ETLinkSender *s = weak;
    dispatch_source_t theSrc = weakSrc;
    if (!s || !theSrc || s->_connectingSrc != theSrc)
      return;

    int soErr = 0;
    socklen_t slen = sizeof(soErr);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &slen) != 0) {
      soErr = errno ? errno : EIO;
    }
    s->_connectingSrc = nil;
    s->_connectingFd = -1;
    s->_connectStartedNs = 0;
    if (soErr == 0 && s->_running && ![s isConnectedOnQueue]) {
      promoteOnCancel = YES;
    } else {
      static int bsdErrLogged = 0;
      if (bsdErrLogged++ < 20) {
        os_log_error(ETLinkLog(),
                     "ET connect failed (BSD) host=%{public}@ port=%u errno=%d",
                     hostObj, (unsigned)candPort, soErr);
      }
      s->_attemptIndex++;
    }
    dispatch_source_cancel(theSrc);
  });
  dispatch_source_set_cancel_handler(src, ^{
    ETLinkSender *s = weak;
    if (promoteOnCancel && s && s->_running && ![s isConnectedOnQueue]) {
      [s promoteConnectedSocket:fd host:hostObj.UTF8String port:candPort];
    } else {
      close(fd);
    }
  });
  dispatch_resume(src);
}

static void ETAppendCandidate(ETConnectCandidate *arr, uint32_t *count,
                              uint32_t maxCount, BOOL useNW, int family,
                              uint16_t port, BOOL includeP2P,
                              const char *host) {
  if (!arr || !count || !host || host[0] == '\0' || *count >= maxCount)
    return;
  ETConnectCandidate *c = &arr[*count];
  c->useNW = useNW;
  c->family = family;
  c->port = port;
  c->includeP2P = includeP2P;
  strlcpy(c->host, host, sizeof(c->host));
  (*count)++;
}

- (void)ensureConnected {
  if ([self isConnectedOnQueue])
    return;

  if (!_unixDenied && _connectingNW == nil && _connectingSrc == nil) {
    if ([self tryUnixConnectImmediate])
      return;
  }

  uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  if (_connectingNW != nil || _connectingSrc != nil) {
    if (now >= _connectStartedNs &&
        (now - _connectStartedNs) < TX_CONNECT_TIMEOUT_NS) {
      return;
    }
    static int timeoutLogged = 0;
    if (timeoutLogged++ < 20) {
      os_log_error(ETLinkLog(),
                   "ET connect timeout (250ms) idx=%u -> next candidate",
                   _attemptIndex);
    }
    [self cancelPendingAttempt];
    _attemptIndex++;

    if (!_unixDenied && [self tryUnixConnectImmediate])
      return;
  }

  if (_attemptIndex >= 1 && ![self isConnectedOnQueue]) {
    [self ensureUdpActiveOnQueue];
  }

  ETConnectCandidate candidates[10];
  uint32_t count = 0;

  char selfIP4[INET_ADDRSTRLEN] = {0};
  bool selfIsLan = false;
  bool hasSelf4 = ETLinkCopyActiveSelfIPv4(selfIP4, sizeof(selfIP4), &selfIsLan);

  // 127.0.0.1:47102 (ET_LINK_PORT) is always the primary endpoint advertised in
  // MediaOutputDevice(requiredNetworkEndpoints:) and works across Cellular, Wi-Fi,
  // Airplane Mode, and Hotspot once MyPEQ runs without LAN-only NECP restrictions.
  ETAppendCandidate(candidates, &count, 10, YES, AF_INET, ET_LINK_PORT, NO,
                    "127.0.0.1");
  ETAppendCandidate(candidates, &count, 10, NO, AF_INET, ET_LINK_PORT, NO,
                    "127.0.0.1");

  if (hasSelf4 && selfIsLan) {
    ETAppendCandidate(candidates, &count, 10, YES, AF_INET, ET_LINK_PORT, YES,
                      selfIP4);
    ETAppendCandidate(candidates, &count, 10, NO, AF_INET, ET_LINK_PORT, NO,
                      selfIP4);
  }

  ETAppendCandidate(candidates, &count, 10, YES, AF_INET6, ET_LINK_PORT, NO,
                    "::1");
  ETAppendCandidate(candidates, &count, 10, NO, AF_INET6, ET_LINK_PORT, NO,
                    "::1");

  if (hasSelf4 && !selfIsLan) {
    ETAppendCandidate(candidates, &count, 10, YES, AF_INET, ET_LINK_PORT, NO,
                      selfIP4);
    ETAppendCandidate(candidates, &count, 10, NO, AF_INET, ET_LINK_PORT, NO,
                      selfIP4);
  }

  if (count == 0)
    return;

  const ETConnectCandidate *cand = &candidates[_attemptIndex % count];
  if (cand->useNW) {
    [self startNWAttemptWithCandidate:cand now:now];
  } else {
    [self startBSDAttemptWithCandidate:cand now:now];
  }
}

/// 送れなくなったので、書き込み可能になるまで待つ。
/// 相手（本体）が止まっていると send は EAGAIN しか返さない。前はそのあいだも
/// 2ms ごとに起きて同じ EAGAIN を引いていた。
/// _kickPending
/// を立てておくのは、待っているあいだ音のスレッドに起こさせないため
/// （起こされても送れない）。pump の頭で下ろされる。
- (void)armWritable {
  atomic_store_explicit(&_kickPending, true, memory_order_release);
  if (_writable && !_writableArmed) {
    dispatch_resume(_writable);
    _writableArmed = YES;
  }
}

/// 書き込み可能になった。レベルトリガなので、止めないと鳴り続ける。
- (void)writableFired {
  if (_writableArmed) {
    dispatch_suspend(_writable);
    _writableArmed = NO;
  }
  [self pump];
}

/// 送信中のチャンクの残りを吐き出す。全部出せたら YES。
/// 端数で止まったら _txOff にバイト位置を残して NO を返す。
/// send が返すのはバイト数で、float の途中で止まりうる。ここをサンプル単位で
/// 数えると端数バイトは送信済みなのに読み位置が戻り、同じサンプルの先頭を
/// 送り直す＝受け側が 1〜3 バイトずれる。だからバイトで数える。
- (BOOL)flushPending {
  if (_nwReady && _nwConn != nil) {
    if (_nwSendInFlight) {
      atomic_store_explicit(&_kickPending, true, memory_order_release);
      return NO;
    }
    if (_txOff >= _txLen) {
      return YES;
    }
    dispatch_data_t payload = dispatch_data_create(
        _txBuf + _txOff, _txLen - _txOff, _q, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    _txOff = _txLen;
    uint32_t chunkSamples = _txSamples;
    _txSamples = 0;
    _nwSendInFlight = YES;
    _sendCalls++;
    atomic_store_explicit(&_kickPending, true, memory_order_release);

    __weak typeof(self) weak = self;
    __weak nw_connection_t weakConn = _nwConn;
    nw_connection_send(
        _nwConn, payload, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true,
        ^(nw_error_t _Nullable error) {
          ETLinkSender *s = weak;
          nw_connection_t c = weakConn;
          if (!s || !c || s->_nwConn != c)
            return;
          s->_nwSendInFlight = NO;
          if (error != nil) {
            int errCode = nw_error_get_error_code(error);
            os_log_error(ETLinkLog(), "ET NW send failed err=%d", errCode);
            [s dropConnection];
            return;
          }
          if (chunkSamples > 0) {
            s->_sentFrames += chunkSamples / 2;
          }
          [s pump];
        });
    return NO;
  }

  while (_txOff < _txLen) {
    _sendCalls++;
    ssize_t sent = send(_fd, _txBuf + _txOff, _txLen - _txOff, 0);
    if (sent > 0) {
      _txOff += (size_t)sent;
      continue;
    }
    if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      [self armWritable];
      return NO;
    }
    os_log_error(ETLinkLog(), "send 失敗 errno=%d", errno);
    [self dropConnection];
    return NO;
  }
  // 送り切ったチャンクだけ数える。途中で止まったぶんは次の pump で数える。
  if (_txSamples) {
    _sentFrames += _txSamples / 2;
    _txSamples = 0;
  }
  return YES;
}

- (void)pump {
  _pumpCount++;
  // **_w を読む前に下ろす。**音のスレッドは積んでから交換するので、
  // ここより後の積みは起こし直し、前の積みは下の _w の読みで見える。
  atomic_exchange_explicit(&_kickPending, false, memory_order_acq_rel);
  if (!_running)
    return;
  if (![self isConnectedOnQueue]) {
    // 繋がっていないあいだはタイマーだけがここへ来る。
    [self ensureConnected];
    if (![self isConnectedOnQueue]) {
      if (_udpActive) {
        [self pumpUdpOnQueue];
      }
      return;
    }
  }
  // 繋がったらタイマーを止める。繋がっているあいだに起こし役が抜けたときは
  // ここで 2ms へ移る。変わらなければ比べて戻るだけ。
  [self retimePump];

  if (![self flushPending])
    return; // 前回の残りが先

  uint64_t w = atomic_load_explicit(&_w, memory_order_acquire);
  uint64_t r = _r;
  if (w <= r)
    return;

  // 1 チャンクずつ _txBuf に組んで吐く。偶数サンプルで切ること、書き手が
  // 1 周先へ行っていたら古いぶんを捨てることは ETLinkEncodeNext の中。
  // w はこの回のあいだ同じ値を渡し続ける（読み切ったら 0 が返って抜ける）。
  uint32_t n;
  while ((n = ETLinkEncodeNext(_txBuf, &_txLen, _ring,
                               ET_LINK_SEND_RING_SAMPLES, w, &r)) != 0) {
    _txOff = 0;
    _txSamples = n;

    // リングから _txBuf へ写した時点で読み位置を進める。送信が途中で止まっても
    // 残りは _txBuf が持っているので、リングを読み直す必要は無い。
    _r = r;

    if (![self flushPending])
      return; // 続きは次の pump
  }
  _r = r;
}

@end

// ---- 受け手 ----

// 受け手は周期で回さず、ソケットの通知（DISPATCH_SOURCE_TYPE_READ）で動く。
//
// 前は 1 本のタイマーを相手の有無で切り替えていた。相手が居ないあいだは
// 20ms（accept 1 回だけ。backlog はカーネルが受けるので、こちらが遅れても相手の
// connect は即座に成功する）、居るあいだは 1ms・leeway 1ms（e6eee22）。
// それでも相手が居るあいだは recv が空振りでも 1000 回/秒起きていた。
// いまは待ち受けの fd と相手の fd にそれぞれ READ
// の通知を置き、届いたときだけ動く。
//
// **溜まりは深くならない。**周期で読んでいたときは、届いてから読むまでに
// 最大 1〜2ms 待っていた。届いた瞬間に読めば、その待ちが消えるだけで、
// 読み位置の置き直し（書き位置から狙いのぶん下げる）は変わらない。
// 谷が深くなる向きの変更ではないので、Ran dry が増えるはずがない。
// **もし増えたらここを疑う。**見る所は Diagnostics の Ran dry と Extension link
// （1024 のままか 2048 へ逃げたか）、それに readEvents / recvCalls。
//
// 相手は 1 つだけ。相手が居るあいだは待ち受けの通知を止め（suspend）、
// 次の接続は backlog で待たせる。止めないと、待たされている接続のぶんだけ
// レベルトリガの READ が鳴り続ける。
//
// **待ち受けが死んでも READ は鳴らない。**裏で止まっていたあいだに iOS
// がソケットを defunct にすると、待ち受けの TCP は閉じられ、来た SYN は RST
// で返される （拡張の connect は errno=61 を繰り返す）。XNU の filt_soread
// は待ち受けの ソケットでは so_comp が空かどうかしか見ず、EOF
// を通知しない。非ブロッキングの accept も so_comp が空なら so_error を見る前に
// EWOULDBLOCK を返す。
// だから死んだかどうかは通知ではなく自分で見に行く（checkListener）。
// defunct は so_error に EBADF を残すので、getsockopt(SO_ERROR) で分かる。
// 見に行くのは、相手が切れたとき（相手と待ち受けは同時に defunct になる）と、
// 相手が居ないあいだの RX_PROBE_NS
// ごと。止められていたあいだに期限が来ていれば、 戻った直後に 1 回撃つ。
#define RX_PROBE_NS (30ull * NSEC_PER_SEC)
#define RX_PROBE_LEEWAY_NS (10ull * NSEC_PER_SEC)
// 作ってからこの時間のうちに捨てた待ち受けは、作り直しの間を倍にしていく（30
// 秒まで）。
#define RX_RELISTEN_QUICK_NS (10ull * NSEC_PER_SEC)

NSNotificationName const ETLinkReceiverStateDidChangeNotification =
    @"ETLinkReceiverStateDidChangeNotification";

@implementation ETLinkReceiver {
  int _listenFd;
  int _listenFd6;
  int _listenFdLan;
  int _listenFdUnix;
  int _udpFd;
  char _listenLanIP[INET_ADDRSTRLEN];
  char _unixSockPath[256];
  int _peerFd;
  _Atomic bool _listeningAtomic;
  _Atomic bool _hasPeerAtomic;
  dispatch_queue_t _q;
  // 待ち受けの fd と相手の fd の READ 通知。どちらも _q の上でだけ触る
  // （start が resume する前を除く）。fd を閉じるのは各 source の cancel
  // handler だけで、-1 にするのは dropPeer / stop / abandonListener。
  dispatch_source_t _acceptSrc;
  dispatch_source_t _acceptSrc6;
  dispatch_source_t _acceptSrcLan;
  dispatch_source_t _acceptSrcUnix;
  dispatch_source_t _udpSrc;
  BOOL _acceptPaused;
  // accept が EAGAIN で空振りした回数（受けたら 0 に戻す）と、待ち受けを
  // 捨てたあと作り直すか。どちらも _q の上でだけ触る。わけは acceptPeer。
  uint32_t _acceptMisses;
  BOOL _relisten;
  // 相手が居ないあいだ、待ち受けが生きているかを見に行くタイマー（checkListener）。
  // 相手が居るあいだは FOREVER に置く。待ち受けと一緒に作り、一緒に捨てる。
  dispatch_source_t _probeSrc;
  // 待ち受けを作った時刻（CLOCK_MONOTONIC_RAW の ns）。主スレッドの start
  // が書き、 _q の listenerClosed が読む（その待ち受けの resume
  // より前に書くので順序は付いている）。
  uint64_t _listenBuiltNs;
  // 作り直しの前に置く秒数。すぐ捨てられる待ち受けが続くと倍にしていく。_q
  // の持ち物。
  uint32_t _relistenDelay;
  dispatch_source_t _peerSrc;
  float *_ring;
  _Atomic uint64_t _w;
  uint64_t _r;
  // 受信したバイトをそのまま溜める。float に切り出すのは境界が揃ってから。
  uint8_t *_rxBuf;
  uint8_t *_udpRxBuf;
  size_t _rxLen;
  uint64_t _badSamples;
  // 今の相手を受けた時点の _receivedFramesAtomic。枯れの判定はこの相手から
  // 受け取った分で見る（累計で見ると 2 本目以降の立ち上がりを枯れと数える）。
  uint64_t _receivedAtAccept;
  _Atomic uint64_t _receivedFramesAtomic;
  _Atomic uint32_t _sampleRateHz;
  _Atomic uint64_t _lastDirectPushNs;
  _Atomic uint64_t _lastUdpRxNs;
  _Atomic uint64_t _lastPacketRxNs;
  _Atomic bool _directSessionActive;
}

+ (ETLinkReceiver *)shared {
  static ETLinkReceiver *s;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    s = [[ETLinkReceiver alloc] init];
  });
  return s;
}

- (instancetype)init {
  if ((self = [super init])) {
    _listenFd = -1;
    _listenFd6 = -1;
    _listenFdLan = -1;
    _listenFdUnix = -1;
    _udpFd = -1;
    _listenLanIP[0] = '\0';
    _unixSockPath[0] = '\0';
    _peerFd = -1;
    _q =
        dispatch_queue_create("cz.lubos.mypeq.link.recv", DISPATCH_QUEUE_SERIAL);
    _ring = calloc(ET_LINK_RECV_RING_SAMPLES, sizeof(float));
    _rxBuf = calloc(1, ET_LINK_RX_BUF_BYTES);
    _udpRxBuf = calloc(1, ET_LINK_CHUNK_BYTES);
    atomic_store_explicit(&_sampleRateHz, 48000u, memory_order_relaxed);
  }
  return self;
}

- (uint64_t)receivedFrames {
  return atomic_load_explicit(&_receivedFramesAtomic, memory_order_relaxed);
}

- (double)sampleRate {
  return (double)atomic_load_explicit(&_sampleRateHz, memory_order_relaxed);
}

- (void)setSampleRate:(double)sampleRate {
  uint32_t hz =
      (sampleRate >= 44099.0 && sampleRate <= 44101.0) ? 44100u : 48000u;
  atomic_store_explicit(&_sampleRateHz, hz, memory_order_relaxed);
}

- (BOOL)listening {
  return atomic_load_explicit(&_listeningAtomic, memory_order_acquire);
}

- (BOOL)hasPeer {
  if (atomic_load_explicit(&_hasPeerAtomic, memory_order_acquire))
    return YES;
  uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  uint64_t lastUdp = atomic_load_explicit(&_lastUdpRxNs, memory_order_acquire);
  if (lastUdp != 0 && now >= lastUdp && (now - lastUdp) < NSEC_PER_SEC)
    return YES;
  uint64_t last =
      atomic_load_explicit(&_lastDirectPushNs, memory_order_acquire);
  if (last == 0)
    return NO;
  return (now >= last) && ((now - last) < NSEC_PER_SEC);
}

- (BOOL)activelyReceiving {
  if (!self.hasPeer)
    return NO;
  uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  uint64_t lastRx = atomic_load_explicit(&_lastPacketRxNs, memory_order_acquire);
  if (lastRx != 0 && now >= lastRx && (now - lastRx) < (1500ull * NSEC_PER_MSEC))
    return YES;
  return (self.bufferedFrames > 0);
}

- (void)notifyStateChanged {
  dispatch_async(dispatch_get_main_queue(), ^{
    [[NSNotificationCenter defaultCenter]
        postNotificationName:ETLinkReceiverStateDidChangeNotification
                      object:nil];
  });
}

/// 溜まりの方針が持つ状態（狙い 1024 / 2048、枯れ・切り詰めの数、溜め直し）。
/// 数と閾値の意味は ETLinkCodec.h。受け手は 1 つしか無いのでプロセスに 1 組。
/// 書くのは音のスレッド（readInterleaved）と繋ぎ直し（resetLinkState）だけ。
static ETLinkJitter gJitter = ET_LINK_JITTER_INIT;

+ (uint32_t)targetFrames {
  return atomic_load_explicit(&gJitter.target, memory_order_relaxed);
}
+ (uint32_t)starveCount {
  return atomic_load_explicit(&gJitter.starveCount, memory_order_relaxed);
}
+ (uint64_t)starveFrames {
  return atomic_load_explicit(&gJitter.starveFrames, memory_order_relaxed);
}
+ (uint32_t)trimCount {
  return atomic_load_explicit(&gJitter.trimCount, memory_order_relaxed);
}
+ (uint64_t)trimFrames {
  return atomic_load_explicit(&gJitter.trimFrames, memory_order_relaxed);
}

/// 繋ぎ直したときに、浅い側から始め直す。
+ (void)resetLinkState {
  ETLinkJitterReset(&gJitter);
}

- (uint32_t)bufferedFrames {
  uint64_t w = atomic_load_explicit(&_w, memory_order_acquire);
  uint64_t r = _r;
  if (w <= r)
    return 0;
  uint64_t samples = w - r;
  if (samples > ET_LINK_RECV_RING_SAMPLES)
    samples = ET_LINK_RECV_RING_SAMPLES;
  return (uint32_t)(samples / 2);
}

- (void)suspendAcceptSourcesOnQueue {
  if (_acceptPaused)
    return;
  if (_acceptSrc)
    dispatch_suspend(_acceptSrc);
  if (_acceptSrc6)
    dispatch_suspend(_acceptSrc6);
  if (_acceptSrcLan)
    dispatch_suspend(_acceptSrcLan);
  if (_acceptSrcUnix)
    dispatch_suspend(_acceptSrcUnix);
  _acceptPaused = YES;
}

- (void)resumeAcceptSourcesOnQueue {
  if (!_acceptPaused)
    return;
  if (_acceptSrc)
    dispatch_resume(_acceptSrc);
  if (_acceptSrc6)
    dispatch_resume(_acceptSrc6);
  if (_acceptSrcLan)
    dispatch_resume(_acceptSrcLan);
  if (_acceptSrcUnix)
    dispatch_resume(_acceptSrcUnix);
  _acceptPaused = NO;
}

- (void)refreshLanListenerOnQueue {
  if (_acceptPaused || _peerFd >= 0 || _listenFd < 0 || !_acceptSrc)
    return;

  char curLan[INET_ADDRSTRLEN] = {0};
  bool hasLan = ETLinkCopyActiveSelfIPv4(curLan, sizeof(curLan), NULL);
  if (hasLan && _listenFdLan >= 0 && strcmp(curLan, _listenLanIP) == 0)
    return;
  if (!hasLan && _listenFdLan < 0)
    return;

  if (_acceptSrcLan) {
    dispatch_source_cancel(_acceptSrcLan);
    _acceptSrcLan = nil;
  }
  _listenFdLan = -1;
  _listenLanIP[0] = '\0';

  if (!hasLan)
    return;

  int fdLan = socket(AF_INET, SOCK_STREAM, 0);
  if (fdLan < 0) {
    os_log_error(ETLinkLog(),
                 "ET receiver LAN socket failed ip=%{public}s errno=%d",
                 curLan, errno);
    return;
  }
  int one = 1;
  setsockopt(fdLan, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

  struct sockaddr_in aLan;
  memset(&aLan, 0, sizeof(aLan));
  aLan.sin_family = AF_INET;
  aLan.sin_port = htons(ET_LINK_PORT);
  if (inet_pton(AF_INET, curLan, &aLan.sin_addr) != 1 ||
      bind(fdLan, (struct sockaddr *)&aLan, sizeof(aLan)) != 0 ||
      listen(fdLan, 8) != 0) {
    os_log_error(ETLinkLog(),
                 "ET receiver LAN bind/listen failed ip=%{public}s errno=%d",
                 curLan, errno);
    close(fdLan);
    return;
  }

  int fl = fcntl(fdLan, F_GETFL, 0);
  if (fl >= 0) {
    fcntl(fdLan, F_SETFL, fl | O_NONBLOCK);
  }

  _listenFdLan = fdLan;
  strlcpy(_listenLanIP, curLan, sizeof(_listenLanIP));

  int lfdLan = fdLan;
  _acceptSrcLan = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                         (uintptr_t)lfdLan, 0, _q);
  __weak typeof(self) weak = self;
  dispatch_source_set_event_handler(_acceptSrcLan, ^{
    [weak acceptPeerFromFd:lfdLan];
  });
  dispatch_source_set_cancel_handler(_acceptSrcLan, ^{
    close(lfdLan);
  });
  dispatch_resume(_acceptSrcLan);
  os_log_error(ETLinkLog(),
               "ET receiver LAN listening ip=%{public}s port=%d",
               _listenLanIP, ET_LINK_PORT);
}

- (BOOL)start {
  if (_listenFd >= 0)
    return YES;
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    os_log_error(ETLinkLog(), "receiver socket failed errno=%d", errno);
    return NO;
  }
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

  struct sockaddr_in a;
  memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_port = htons(ET_LINK_PORT);
  inet_pton(AF_INET, ET_LINK_HOST, &a.sin_addr);

  if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0) {
    os_log_error(ETLinkLog(), "bind failed errno=%d", errno);
    close(fd);
    return NO;
  }
  if (listen(fd, 8) != 0) {
    os_log_error(ETLinkLog(), "listen failed errno=%d", errno);
    close(fd);
    return NO;
  }
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl >= 0) {
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
  }

  int fd6 = socket(AF_INET6, SOCK_STREAM, 0);
  if (fd6 >= 0) {
    setsockopt(fd6, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof(one));
    setsockopt(fd6, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in6 a6;
    memset(&a6, 0, sizeof(a6));
    a6.sin6_family = AF_INET6;
    a6.sin6_port = htons(ET_LINK_PORT);
    a6.sin6_addr = in6addr_loopback;
    if (bind(fd6, (struct sockaddr *)&a6, sizeof(a6)) != 0 ||
        listen(fd6, 8) != 0) {
      os_log_error(ETLinkLog(), "receiver v6 bind/listen failed errno=%d", errno);
      close(fd6);
      fd6 = -1;
    } else {
      int fl6 = fcntl(fd6, F_GETFL, 0);
      if (fl6 >= 0) {
        fcntl(fd6, F_SETFL, fl6 | O_NONBLOCK);
      }
    }
  }

  int ufd = socket(AF_INET, SOCK_DGRAM, 0);
  if (ufd >= 0) {
    setsockopt(ufd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    int rcvbuf = 262144;
    setsockopt(ufd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
    struct sockaddr_in au;
    memset(&au, 0, sizeof(au));
    au.sin_family = AF_INET;
    au.sin_port = htons(ET_LINK_PORT);
    inet_pton(AF_INET, ET_LINK_HOST, &au.sin_addr);
    if (bind(ufd, (struct sockaddr *)&au, sizeof(au)) != 0) {
      os_log_error(ETLinkLog(), "ET receiver UDP bind failed errno=%d", errno);
      close(ufd);
      ufd = -1;
    } else {
      int flu = fcntl(ufd, F_GETFL, 0);
      if (flu >= 0) {
        fcntl(ufd, F_SETFL, flu | O_NONBLOCK);
      }
    }
  }

  int fdUnix = -1;
  char unixPath[256] = {0};
  if (ETLinkCopyUnixSocketPath(unixPath, sizeof(unixPath))) {
    unlink(unixPath);
    fdUnix = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fdUnix >= 0) {
      struct sockaddr_un sun;
      memset(&sun, 0, sizeof(sun));
      sun.sun_family = AF_UNIX;
      strlcpy(sun.sun_path, unixPath, sizeof(sun.sun_path));
      sun.sun_len = (uint8_t)sizeof(sun);
      if (bind(fdUnix, (struct sockaddr *)&sun, (socklen_t)sizeof(sun)) != 0 ||
          listen(fdUnix, 8) != 0) {
        os_log_error(ETLinkLog(), "ET receiver UNIX bind/listen failed errno=%d",
                     errno);
        close(fdUnix);
        unlink(unixPath);
        fdUnix = -1;
      } else {
        chmod(unixPath, 0660);
        int flUnix = fcntl(fdUnix, F_GETFL, 0);
        if (flUnix >= 0) {
          fcntl(fdUnix, F_SETFL, flUnix | O_NONBLOCK);
        }
      }
    }
  }

  _listenFd = fd;
  _listenFd6 = fd6;
  _listenFdLan = -1;
  _listenFdUnix = fdUnix;
  _udpFd = ufd;
  _listenLanIP[0] = '\0';
  if (fdUnix >= 0) {
    strlcpy(_unixSockPath, unixPath, sizeof(_unixSockPath));
  } else {
    _unixSockPath[0] = '\0';
  }
  atomic_store_explicit(&_lastUdpRxNs, 0, memory_order_release);
  atomic_store_explicit(&_listeningAtomic, true, memory_order_release);
  _listenBuiltNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  _rxLen = 0;
  os_log_error(ETLinkLog(),
               "ET receiver listening port=%d lo4=127.0.0.1 lo6=%d udp=%d unix=%d",
               ET_LINK_PORT, (fd6 >= 0 ? 1 : 0), (ufd >= 0 ? 1 : 0),
               (fdUnix >= 0 ? 1 : 0));

  _readEvents = 0;
  _recvCalls = 0;

  // 待ち受けの fd の READ は「accept できる接続がある」の意味。
  // cancel handler は fd を値で捕まえる（ivar を読むと、閉じる fd が
  // 後から入れ替わった値になりうる）。
  // 作り直しを cancel handler から始めるのは、古い fd を閉じた後でないと
  // 同じ口に bind できない（SO_REUSEADDR でも listen 中の口は
  // EADDRINUSE）から。
  int lfd = fd;
  _acceptSrc =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)lfd, 0, _q);
  __weak typeof(self) weak = self;
  dispatch_source_set_event_handler(_acceptSrc, ^{
    [weak acceptPeerFromFd:lfd];
  });
  dispatch_source_set_cancel_handler(_acceptSrc, ^{
    close(lfd);
    [weak listenerClosed];
  });

  if (fd6 >= 0) {
    int lfd6 = fd6;
    _acceptSrc6 = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                         (uintptr_t)lfd6, 0, _q);
    dispatch_source_set_event_handler(_acceptSrc6, ^{
      [weak acceptPeerFromFd:lfd6];
    });
    dispatch_source_set_cancel_handler(_acceptSrc6, ^{
      close(lfd6);
    });
  } else {
    _acceptSrc6 = nil;
  }

  if (ufd >= 0) {
    int lufd = ufd;
    _udpSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)lufd,
                                     0, _q);
    dispatch_source_set_event_handler(_udpSrc, ^{
      [weak readUdp];
    });
    dispatch_source_set_cancel_handler(_udpSrc, ^{
      close(lufd);
    });
  } else {
    _udpSrc = nil;
  }

  if (fdUnix >= 0) {
    int lfdUnix = fdUnix;
    NSString *unixPathObj = [NSString stringWithUTF8String:unixPath];
    _acceptSrcUnix = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                            (uintptr_t)lfdUnix, 0, _q);
    dispatch_source_set_event_handler(_acceptSrcUnix, ^{
      [weak acceptPeerFromFd:lfdUnix];
    });
    dispatch_source_set_cancel_handler(_acceptSrcUnix, ^{
      close(lfdUnix);
      if (unixPathObj.length > 0) {
        unlink(unixPathObj.fileSystemRepresentation);
      }
    });
  } else {
    _acceptSrcUnix = nil;
  }

  _acceptSrcLan = nil;
  _acceptPaused = NO;
  _acceptMisses = 0;

  // 待ち受けが死んでいないかを見に行く（わけは上の「待ち受けが死んでも」）。
  // suspend はしない（止めるときは FOREVER に置く）ので、cancel
  // だけで捨てられる。
  // **accept の source を起こす前に作る。**listen した時点で拡張の connect
  // が積まれていることがあり （200ms ごとに繋ぎ直している）、起こした途端に _q
  // で acceptPeer が走る。後から作ると、 acceptPeer が FOREVER
  // に置いた後でここが 5 秒に置き直し、相手が居る間も見回りが続く。
  _probeSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
  dispatch_source_set_timer(
      _probeSrc, dispatch_time(DISPATCH_TIME_NOW, (int64_t)RX_PROBE_NS),
      RX_PROBE_NS, RX_PROBE_LEEWAY_NS);
  dispatch_source_set_event_handler(_probeSrc, ^{
    [weak checkListener];
  });
  dispatch_resume(_probeSrc);
  dispatch_resume(_acceptSrc);
  if (_acceptSrc6)
    dispatch_resume(_acceptSrc6);
  if (_acceptSrcUnix)
    dispatch_resume(_acceptSrcUnix);
  if (_udpSrc)
    dispatch_resume(_udpSrc);
  dispatch_async(_q, ^{
    [weak refreshLanListenerOnQueue];
  });
  return YES;
}

/// 待ち受けと相手を畳む。非同期なのは前のまま。
/// 使っていない（AudioIO は keepListening: true でしか呼ばない）。
/// stop の直後に start すると、まだ _listenFd が残っていて start が何もしない
/// 競合が前からある。使い始めるときに直すこと。
- (void)stop {
  atomic_store_explicit(&_directSessionActive, false, memory_order_relaxed);
  atomic_store_explicit(&_lastDirectPushNs, 0, memory_order_release);
  atomic_store_explicit(&_lastUdpRxNs, 0, memory_order_release);
  atomic_store_explicit(&_lastPacketRxNs, 0, memory_order_release);
  atomic_store_explicit(&_listeningAtomic, false, memory_order_release);
  atomic_store_explicit(&_hasPeerAtomic, false, memory_order_release);
  dispatch_async(_q, ^{
    // 止まっている待ち受けは cancel handler が呼ばれないので、
    // dropPeer が先に resume してから cancel する。
    [self dropPeer];
    [self resumeAcceptSourcesOnQueue];
    self->_relisten = NO;
    if (self->_probeSrc) {
      dispatch_source_cancel(self->_probeSrc);
      self->_probeSrc = nil;
    }
    if (self->_udpSrc) {
      dispatch_source_cancel(self->_udpSrc);
      self->_udpSrc = nil;
    }
    if (self->_acceptSrcUnix) {
      dispatch_source_cancel(self->_acceptSrcUnix);
      self->_acceptSrcUnix = nil;
    }
    if (self->_acceptSrcLan) {
      dispatch_source_cancel(self->_acceptSrcLan);
      self->_acceptSrcLan = nil;
    }
    if (self->_acceptSrc6) {
      dispatch_source_cancel(self->_acceptSrc6);
      self->_acceptSrc6 = nil;
    }
    if (self->_acceptSrc) {
      dispatch_source_cancel(self->_acceptSrc);
      self->_acceptSrc = nil;
    }
    self->_listenFd = -1;
    self->_listenFd6 = -1;
    self->_listenFdLan = -1;
    self->_listenFdUnix = -1;
    self->_udpFd = -1;
    self->_listenLanIP[0] = '\0';
    self->_unixSockPath[0] = '\0';
    self->_rxLen = 0;
  });
}

/// チャンク本体をリングへ写す。
/// 非有限値は ETLinkRingWrite が 0 に置き換えて数を返す（NaN を 1 つ通すと
/// IIR
/// の状態が戻らなくなるので落とす。黙って埋めると原因が見えないので数える）。
- (void)writeSamples:(const uint8_t *)bytes count:(uint32_t)count {
  uint64_t w = atomic_load_explicit(&_w, memory_order_relaxed);
  uint64_t badBefore = _badSamples;
  _badSamples +=
      ETLinkRingWrite(_ring, ET_LINK_RECV_RING_SAMPLES, w, bytes, count);
  atomic_store_explicit(&_w, w + count, memory_order_release);
  atomic_fetch_add_explicit(&_receivedFramesAtomic, count / 2,
                            memory_order_relaxed);

  uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  uint64_t prev =
      atomic_exchange_explicit(&_lastPacketRxNs, now, memory_order_release);
  if (prev == 0 ||
      (now > prev && (now - prev) >= (1500ull * NSEC_PER_MSEC))) {
    [self notifyStateChanged];
  }

  // ここで出さないと、同期ずれを伴わない非有限値（送り手側で既に壊れている音）が
  // 黙って 0 に置き換わる。consume 側の bad=
  // は同期ずれが起きたときしか通らない。
  if (_badSamples > badBefore) {
    static int logged = 0;
    if (logged++ < 20) {
      os_log_error(ETLinkLog(), "ET 非有限値 %llu 個を 0 にした 累計=%llu",
                   (unsigned long long)(_badSamples - badBefore),
                   (unsigned long long)_badSamples);
    }
  }
}

/// ETLinkConsume が取り出したチャンクを受ける。ctx は ETLinkReceiver。
static void ETLinkReceiverTakeChunk(void *ctx, const uint8_t *payload,
                                    uint32_t count) {
  [(__bridge ETLinkReceiver *)ctx writeSamples:payload count:count];
}

/// 溜めたバイト列から取り出せるチャンクを全部取り出し、残りを先頭へ寄せる。
/// ヘッダが揃わない端数・本体が届いていないチャンクはそのまま次の recv
/// へ持ち越す。 ヘッダの検算と 1 バイトずつの再同期は ETLinkConsume の中。
- (void)consume {
  size_t skipped = ETLinkConsume(_rxBuf, &_rxLen, ETLinkReceiverTakeChunk,
                                 (__bridge void *)self);
  if (skipped > 0) {
    static int logged = 0;
    if (logged++ < 20) {
      os_log_error(ETLinkLog(), "ET 同期ずれ %zu バイト読み飛ばし bad=%llu",
                   skipped, (unsigned long long)_badSamples);
    }
  }
}

/// 待ち受けに接続が来た。_q の上で呼ばれる。
/// 相手は 1 つだけ。受けたら待ち受けの通知を止め、次の接続は backlog に待たせる
/// （止めないと、待たされている接続のぶんだけレベルトリガの READ
/// が鳴り続ける）。 再開は dropPeer。
- (void)acceptPeerFromFd:(int)lfd {
  if (lfd < 0 || _listenFd < 0 || _peerFd >= 0)
    return;
  struct sockaddr_storage peerAddr;
  socklen_t peerLen = sizeof(peerAddr);
  memset(&peerAddr, 0, sizeof(peerAddr));
  int c = accept(lfd, (struct sockaddr *)&peerAddr, &peerLen);
  // **失敗を黙って捨てると空回りしうる。**周期で回していたときは、失敗しても
  // 次の accept は 20ms 後だった。レベルトリガの READ では、fd が読める
  // ままなら handler がすぐまた呼ばれ、_q が CPU を 1 本使い切る。
  //
  // fd や記憶域が尽きた（EMFILE / ENFILE / ENOBUFS /
  // ENOMEM）ときは作り直さない。 作り直しても足りないものは増えない（閉じた 1
  // 本を socket がすぐ使う）。 XNU の accept は so_comp から外してから fd
  // を取り、取れなければその接続を 閉じて捨てる（rdar://8554930）ので、READ
  // は鳴り続けないはずだが、 念のため待ち受けの通知を 1
  // 秒止める（pauseAcceptBriefly）。
  //
  // それ以外（ECONNABORTED や EINVAL など）は待ち受けを捨てて作り直す。
  // 作り直しの間は listenerClosed が延ばす。
  // **defunct の待ち受けはここへ来ない。**READ が鳴らず、accept も EWOULDBLOCK
  // を 返すだけだから（上の「待ち受けが死んでも」）。そちらは checkListener
  // が拾う。
  //
  // EAGAIN だけは様子を見る。読めると言われて何も無いのは 1 回なら空振りで
  // 済むが、同じ理由で鳴り続けることもありうるので、受けられないまま
  // 空振りが 64 回たまったら同じく作り直す（受けたら数え直す）。
  if (c < 0) {
    int e = errno;
    if ((e == EAGAIN || e == EWOULDBLOCK || e == EINTR) && ++_acceptMisses < 64)
      return;
    if (e == EMFILE || e == ENFILE || e == ENOBUFS || e == ENOMEM) {
      static int logged = 0;
      if (logged++ < 20)
        os_log_error(ETLinkLog(), "ET accept 失敗 errno=%d 1 秒止める", e);
      [self pauseAcceptBriefly];
      return;
    }
    [self abandonListener:e];
    return;
  }
  BOOL fromUnix = (lfd == _listenFdUnix);
  if (fromUnix) {
    peerAddr.ss_family = AF_UNIX;
  }
  if (!fromUnix && !ETIsOwnLocalAddress((const struct sockaddr *)&peerAddr)) {
    char peerStr[INET6_ADDRSTRLEN];
    ETFormatSockaddr((const struct sockaddr *)&peerAddr, peerStr,
                     sizeof(peerStr));
    static int rejLogged = 0;
    if (rejLogged++ < 20) {
      os_log_error(ETLinkLog(), "ET rejected external peer=%{public}s",
                   peerStr);
    }
    close(c);
    return;
  }

  _acceptMisses = 0;
  // 相手が居るあいだは待ち受けを見に行かない（見るのは切れたとき）。
  if (_probeSrc)
    dispatch_source_set_timer(_probeSrc, DISPATCH_TIME_FOREVER, RX_PROBE_NS, 0);
  int one = 1;
  setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  if (!fromUnix) {
    setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  }
  int fl = fcntl(c, F_GETFL, 0);
  if (fl >= 0) {
    fcntl(c, F_SETFL, fl | O_NONBLOCK);
  }
  _peerFd = c;
  atomic_store_explicit(&_hasPeerAtomic, true, memory_order_release);
  atomic_store_explicit(&_lastPacketRxNs,
                        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW),
                        memory_order_release);
  _rxLen = 0; // 前の相手の書きかけを新しいストリームに混ぜない
  _receivedAtAccept =
      atomic_load_explicit(&_receivedFramesAtomic, memory_order_relaxed);
  atomic_store_explicit(&_directSessionActive, false, memory_order_relaxed);
  atomic_store_explicit(&_lastDirectPushNs, 0, memory_order_release);
  // **浅い側から始め直す。**前の相手で枯れて深くしたぶんを
  // 引き継ぐと、一度の混み合いで遅れが増えたまま固定される。
  [ETLinkReceiver resetLinkState];

  char peerStr[INET6_ADDRSTRLEN];
  ETFormatSockaddr((const struct sockaddr *)&peerAddr, peerStr, sizeof(peerStr));
  os_log_error(ETLinkLog(), "ET accepted peer=%{public}s", peerStr);

  // 相手の fd の READ は「読めるものがある」または「切れた」の意味。
  // 受けた時点で届いていたぶんも、resume すれば鳴る（レベルトリガ）。
  _peerSrc =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)c, 0, _q);
  __weak typeof(self) weak = self;
  dispatch_source_set_event_handler(_peerSrc, ^{
    [weak readPeer];
  });
  dispatch_source_set_cancel_handler(_peerSrc, ^{
    close(c);
  });
  dispatch_resume(_peerSrc);

  [self suspendAcceptSourcesOnQueue];
  [self notifyStateChanged];
}

/// fd が尽きたときに、待ち受けの通知を 1 秒止める。_q の上で呼ぶ。
/// 止めるのに使うのは相手が居るときと同じ _acceptPaused なので、その間に
/// stop が来ても dropPeer が resume してから cancel する（止めたままの source
/// は cancel handler が呼ばれず、解放するとクラッシュする）。abandonListener
/// も同じ。
- (void)pauseAcceptBriefly {
  if (_acceptPaused || !_acceptSrc)
    return;
  [self suspendAcceptSourcesOnQueue];
  dispatch_source_t src = _acceptSrc;
  __weak typeof(self) weak = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC), _q, ^{
    ETLinkReceiver *s = weak;
    if (!s)
      return;
    // 止めた本人のまま、まだ止まっているときだけ戻す（作り直し・stop
    // の後は触らない）。
    if (s->_acceptSrc == src && s->_acceptPaused && s->_peerFd < 0) {
      [s resumeAcceptSourcesOnQueue];
    }
  });
}

/// 待ち受けが生きているかを見に行く。_q の上で呼ぶ。相手が居るあいだは見ない
/// （待ち受けは止めてあり、相手と待ち受けは同時に defunct になるので、相手が
/// 切れたとき dropPeer から見れば足りる）。
/// defunct は so_error に EBADF を残す。SO_ERROR は読むと 0 に戻るが、
/// 0 でなければどのみち捨てるので構わない。getsockopt 自体が失敗しても捨てる。
/// accept を撃って確かめる形は使えない（EWOULDBLOCK が先に返る）。
- (void)checkListener {
  if (_listenFd < 0 || _peerFd >= 0)
    return;
  int e = 0;
  socklen_t l = sizeof(e);
  if (getsockopt(_listenFd, SOL_SOCKET, SO_ERROR, &e, &l) != 0)
    e = errno ? errno : EBADF;
  if (e == 0 && _listenFd6 >= 0) {
    socklen_t l6 = sizeof(e);
    if (getsockopt(_listenFd6, SOL_SOCKET, SO_ERROR, &e, &l6) != 0)
      e = errno ? errno : EBADF;
  }
  if (e == 0 && _udpFd >= 0) {
    socklen_t lu = sizeof(e);
    if (getsockopt(_udpFd, SOL_SOCKET, SO_ERROR, &e, &lu) != 0)
      e = errno ? errno : EBADF;
  }
  if (e != 0) {
    [self abandonListener:e];
    return;
  }
  if (_listenFdLan >= 0) {
    int eLan = 0;
    socklen_t lLan = sizeof(eLan);
    if (getsockopt(_listenFdLan, SOL_SOCKET, SO_ERROR, &eLan, &lLan) != 0)
      eLan = errno ? errno : EBADF;
    if (eLan != 0 && !_acceptPaused) {
      if (_acceptSrcLan) {
        dispatch_source_cancel(_acceptSrcLan);
        _acceptSrcLan = nil;
      }
      _listenFdLan = -1;
      _listenLanIP[0] = '\0';
    }
  }
  if (!_acceptPaused) {
    [self refreshLanListenerOnQueue];
  }
}

/// 使えなくなった待ち受けを捨てる。_q の上で呼ぶ。
/// 相手が居ないときにしか来ない（acceptPeer は相手が居れば accept しない。
/// checkListener も相手が居れば見ない）。止めてあるのは pauseAcceptBriefly の
/// 1 秒だけで、そのときは resume してから cancel する。作り直しは cancel
/// handler が fd を閉じた後の listenerClosed から。
- (void)abandonListener:(int)err {
  static int logged = 0;
  if (logged++ < 20) {
    os_log_error(ETLinkLog(), "ET receiver defunct errno=%d -> relisten", err);
  }
  atomic_store_explicit(&_listeningAtomic, false, memory_order_release);
  atomic_store_explicit(&_lastUdpRxNs, 0, memory_order_release);
  _relisten = YES;
  if (_probeSrc) {
    dispatch_source_cancel(_probeSrc);
    _probeSrc = nil;
  }
  [self resumeAcceptSourcesOnQueue];
  if (_udpSrc) {
    dispatch_source_cancel(_udpSrc);
    _udpSrc = nil;
  }
  if (_acceptSrcUnix) {
    dispatch_source_cancel(_acceptSrcUnix);
    _acceptSrcUnix = nil;
  }
  if (_acceptSrcLan) {
    dispatch_source_cancel(_acceptSrcLan);
    _acceptSrcLan = nil;
  }
  if (_acceptSrc6) {
    dispatch_source_cancel(_acceptSrc6);
    _acceptSrc6 = nil;
  }
  if (_acceptSrc) {
    dispatch_source_cancel(_acceptSrc);
    _acceptSrc = nil;
  }
  _listenFd = -1;
  _listenFd6 = -1;
  _listenFdLan = -1;
  _listenFdUnix = -1;
  _udpFd = -1;
  _listenLanIP[0] = '\0';
  _unixSockPath[0] = '\0';
  _acceptMisses = 0;
}

- (void)readUdp {
  _readEvents++;
  for (int pass = 0; pass < 16; pass++) {
    if (_udpFd < 0 || !_udpRxBuf)
      return;
    struct sockaddr_storage peerAddr;
    socklen_t peerLen = sizeof(peerAddr);
    memset(&peerAddr, 0, sizeof(peerAddr));
    ssize_t n = recvfrom(_udpFd, _udpRxBuf, ET_LINK_CHUNK_BYTES, 0,
                         (struct sockaddr *)&peerAddr, &peerLen);
    _recvCalls++;
    if (n < 0) {
      if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)
        return;
      return;
    }
    if (_peerFd >= 0)
      continue;
    if (!ETIsOwnLocalAddress((const struct sockaddr *)&peerAddr))
      continue;
    if (n < (ssize_t)ET_LINK_HDR_BYTES)
      continue;

    uint64_t magic = 0;
    uint32_t count = 0;
    memcpy(&magic, _udpRxBuf, sizeof(magic));
    memcpy(&count, _udpRxBuf + 8, sizeof(count));
    if (magic != ET_LINK_MAGIC || count == 0 || (count & 1u) != 0 ||
        count > ET_LINK_MAX_SAMPLES)
      continue;
    size_t expectedBytes = ET_LINK_HDR_BYTES + (size_t)count * sizeof(float);
    if ((size_t)n != expectedBytes)
      continue;

    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    uint64_t prev = atomic_load_explicit(&_lastUdpRxNs, memory_order_relaxed);
    if (prev == 0 || now < prev || (now - prev) >= NSEC_PER_SEC) {
      _receivedAtAccept =
          atomic_load_explicit(&_receivedFramesAtomic, memory_order_relaxed);
      [ETLinkReceiver resetLinkState];
      char peerStr[INET6_ADDRSTRLEN];
      ETFormatSockaddr((const struct sockaddr *)&peerAddr, peerStr,
                       sizeof(peerStr));
      os_log_error(ETLinkLog(), "ET UDP rx active peer=%{public}s bytes=%zd",
                   peerStr, n);
    }
    atomic_store_explicit(&_lastUdpRxNs, now, memory_order_release);
    [self writeSamples:_udpRxBuf + ET_LINK_HDR_BYTES count:count];
  }
}

/// 待ち受けの fd を閉じた。_q の上で（cancel handler から）呼ばれる。
/// stop で畳んだときは何もしない。
///
/// **間は作り直しをまたいで延ばす。**relistenAfter の倍々は start
/// が失敗したときしか
/// 効かず、作るたびに成功してすぐ捨てられる形（同じ理由で毎回 abandon
/// される）では 主スレッドと _q を往復し続ける。作ってから RX_RELISTEN_QUICK_NS
/// のうちに 捨てたなら前の間を倍に（1, 2, 4 … 30
/// 秒）、長く持ったなら待たずに作り直す。
- (void)listenerClosed {
  if (!_relisten)
    return;
  _relisten = NO;
  uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  if (now - _listenBuiltNs < RX_RELISTEN_QUICK_NS) {
    _relistenDelay = _relistenDelay == 0
                         ? 1
                         : (_relistenDelay * 2 > 30 ? 30 : _relistenDelay * 2);
  } else {
    _relistenDelay = 0;
  }
  uint32_t delay = _relistenDelay;
  uint32_t retry = delay == 0 ? 1 : (delay * 2 > 30 ? 30 : delay * 2);
  // start は AudioIO と同じ主スレッドで呼ぶ（_listenFd
  // を見て二重に作らないため）。
  dispatch_after(
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay * NSEC_PER_SEC),
      dispatch_get_main_queue(), ^{
        [self relistenAfter:retry];
      });
}

/// 待ち受けを作り直す。主スレッドで呼ぶ。
/// AudioIO が先に作り直していれば start は何もしない。作れなければ間を倍に
/// 延ばして（30 秒まで）また試す。AudioIO.start() も !listening を見て作るが、
/// 音が回り続けているあいだは呼ばれないので、それを待たない。
- (void)relistenAfter:(uint32_t)retrySeconds {
  if ([self start])
    return;
  uint32_t next = retrySeconds * 2 > 30 ? 30 : retrySeconds * 2;
  dispatch_after(
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)retrySeconds * NSEC_PER_SEC),
      dispatch_get_main_queue(), ^{
        [self relistenAfter:next];
      });
}

/// 相手の fd が読める（または切れた）。_q の上で呼ばれる。
/// 前の pump の相手側の半分。
- (void)readPeer {
  _readEvents++;
  // 1 回の通知で読むのは 8 回まで。残りがあればレベルトリガでまた来る。
  for (int pass = 0; pass < 8; pass++) {
    if (_peerFd < 0)
      return;
    // consume の後は必ず 1 チャンク未満しか残らないので届かないはず。
    // 前は黙って return していたが、レベルトリガでは同じ通知が鳴り続けて
    // 空回りになる（もともと二度と進まない詰まりだった）。切って繋ぎ直させる。
    if (_rxLen >= ET_LINK_RX_BUF_BYTES) {
      os_log_error(ETLinkLog(), "ET 受信バッファが溢れた 切断する");
      [self dropPeer];
      return;
    }
    ssize_t n =
        recv(_peerFd, _rxBuf + _rxLen, ET_LINK_RX_BUF_BYTES - _rxLen, 0);
    _recvCalls++;
    if (n == 0) {
      os_log(ETLinkLog(), "相手が切断した");
      [self dropPeer];
      return;
    }
    if (n < 0) {
      if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)
        return;
      os_log_error(ETLinkLog(), "recv 失敗 errno=%d", errno);
      [self dropPeer];
      return;
    }
    // n は 4 の倍数とは限らない。端数は _rxBuf に残したまま次の recv と繋ぐ。
    _rxLen += (size_t)n;
    [self consume];
  }
}

/// 相手を手放して、次の接続を受けられる状態へ戻す。_q の上で呼ぶ。
/// **ここでは fd を close しない。**fd は _peerSrc の cancel handler が閉じる。
/// 監視中の fd を先に閉じるのは未定義で、cancel handler は libdispatch が
/// 登録を外したあとに 1 度だけ呼ばれる。hasPeer は先に false になる
/// （音のスレッドは _peerFd の int を読むだけ）。
- (void)dropPeer {
  if (_peerSrc) {
    dispatch_source_cancel(_peerSrc);
    _peerSrc = nil;
  }
  _peerFd = -1;
  atomic_store_explicit(&_hasPeerAtomic, false, memory_order_release);
  atomic_store_explicit(&_lastPacketRxNs, 0, memory_order_release);
  _rxLen = 0;
  // suspend 中の source は cancel handler が呼ばれない。待ち受けの再開は
  // 次の接続を受けるためだけでなく、stop で畳むための resume でもある。
  [self resumeAcceptSourcesOnQueue];
  // 相手が切れたのは、iOS が相手と待ち受けを一緒に defunct
  // にしたせいかもしれない。
  // その場で見て、生きていれば相手が居ないあいだの見回りへ戻す。
  [self checkListener];
  if (_probeSrc) {
    dispatch_source_set_timer(
        _probeSrc, dispatch_time(DISPATCH_TIME_NOW, (int64_t)RX_PROBE_NS),
        RX_PROBE_NS, RX_PROBE_LEEWAY_NS);
  }
  [self notifyStateChanged];
}

- (uint32_t)readInterleaved:(float *)out frames:(uint32_t)frames {
  uint64_t w = atomic_load_explicit(&_w, memory_order_acquire);
  uint64_t r = _r;
  if (w <= r) {
    uint64_t lastRx =
        atomic_load_explicit(&_lastPacketRxNs, memory_order_acquire);
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (!self.hasPeer || lastRx == 0 ||
        (now > lastRx && (now - lastRx) > (250ull * NSEC_PER_MSEC))) {
      _r = 0;
      atomic_store_explicit(&gJitter.refilling, false, memory_order_relaxed);
      atomic_store_explicit(&gJitter.refillWaits, 0, memory_order_relaxed);
      if (out && frames > 0) {
        memset(out, 0, (size_t)frames * 2u * sizeof(float));
      }
      return 0;
    }
  }
  // 貼り直し・溜まりすぎの切り詰め・溜め直し・枯れの数え方・2048 への逃げは
  // ETLinkJitterRead の中（説明もそちら）。ここは状態を渡してログを書くだけ。
  //
  // **鳴る前の空回りは枯れではない。**相手が居るかと受信済みのフレーム数を渡すのは
  // そのため（相手が繋がる前も音のコールバックは回っていて、毎枠足りない）。
  // **渡すのは今の相手から受けた分。**累計を渡すと、起動から 1 秒鳴った後は
  // 繋ぎ直すたびに立ち上がりの溜め込みを枯れと数え、3 回で 2048 へ逃げていた。
  ETLinkStarve starve;
  uint64_t total = self.receivedFrames;
  uint64_t base = _receivedAtAccept;
  uint64_t received = total > base ? total - base : 0;
  uint32_t got =
      ETLinkJitterRead(&gJitter, _ring, ET_LINK_RECV_RING_SAMPLES, w, &r, out,
                       frames, self.hasPeer, received, &starve);
  if (starve.counted) {
    // **最初の何回かだけ書き出す。**毎枠出すと洪水になって、
    // 肝心の間隔が読めなくなる。頻度は Diagnostics の数で見る。
    static int logged = 0;
    if (logged++ < 40) {
      os_log_error(ETLinkLog(),
                   "ET 枯れ 埋め=%u/%u 溜まり=%llu 狙い=%u 受信=%llu 連=%u",
                   starve.filledFrames, starve.wantFrames,
                   (unsigned long long)starve.bufferedFrames, starve.target,
                   (unsigned long long)received, starve.runBefore + 1);
    }
  }
  _r = r;
  return got;
}

- (void)pushInterleaved:(const float *)samples
                 frames:(uint32_t)frames
               channels:(uint32_t)channels {
  if (!samples || frames == 0 || channels == 0 || !_ring)
    return;

  bool expected = false;
  if (atomic_compare_exchange_strong_explicit(&_directSessionActive, &expected,
                                              true, memory_order_acq_rel,
                                              memory_order_relaxed)) {
    _receivedAtAccept = self.receivedFrames;
    [ETLinkReceiver resetLinkState];
  }

  uint64_t w = atomic_load_explicit(&_w, memory_order_relaxed);
  uint64_t at = w % ET_LINK_RECV_RING_SAMPLES;
  for (uint32_t i = 0; i < frames; i++) {
    float l = samples[(size_t)i * channels];
    float r = (channels > 1) ? samples[(size_t)i * channels + 1] : l;
    if (!isfinite(l))
      l = 0.0f;
    if (!isfinite(r))
      r = 0.0f;
    _ring[at] = l;
    if (++at == ET_LINK_RECV_RING_SAMPLES)
      at = 0;
    _ring[at] = r;
    if (++at == ET_LINK_RECV_RING_SAMPLES)
      at = 0;
  }
  atomic_store_explicit(&_w, w + (uint64_t)frames * 2u, memory_order_release);
  atomic_fetch_add_explicit(&_receivedFramesAtomic, (uint64_t)frames,
                            memory_order_relaxed);
  uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  atomic_store_explicit(&_lastDirectPushNs, now, memory_order_release);
  atomic_store_explicit(&_lastPacketRxNs, now, memory_order_release);
}

@end
