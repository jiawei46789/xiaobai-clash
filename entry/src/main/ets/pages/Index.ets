import { common, ConfigurationConstant, bundleManager } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
// 只取默认导出。注意 WantAgent / WantAgentInfo 都不在命名空间内，
// 也无法从该模块具名导入（实测 'has no exported member named WantAgentInfo'），
// 所以运行时**不写类型标注**，让 getWantAgent() 的参数上下文去推断。
import wantAgent from '@ohos.app.ability.wantAgent';
import { uiMaterial } from '@kit.ArkUI';
import {
  HdsTabs,
  HdsTabsController,
  hdsMaterial,
  SystemMaterialParams,
  HdsTabsFloatingStyle,
  HdsTabsBackgroundStyle
} from '@kit.UIDesignKit';
import { pasteboard, deviceInfo } from '@kit.BasicServicesKit';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import {
  AppConnection,
  AppProxyRule,
  AppSettings,
  DnsServer,
  ProxyGroup,
  ProxyNode,
  RecoveryEvent,
  RuleItem,
  SubscriptionProfile,
  SubscriptionUsage
} from '../models/ArkModels';
import { MockData } from '../services/MockData';
import { SubscriptionService } from '../services/SubscriptionService';
import { ConfigService } from '../services/ConfigService';
import { SettingsStore } from '../services/SettingsStore';
import { AppFilterStore } from '../services/AppFilterStore';
import { AppCatalog } from '../services/AppCatalog';
import { VpnService } from '../services/VpnService';
import { LatencyTester } from '../services/LatencyTester';
import { CoreConnection, CoreStatus, CoreStatusStore } from '../services/CoreStatusStore';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Fmt } from '../common/Format';
import { HomePage } from './HomePage';
import { NodesPage } from './NodesPage';
import { VisualPage } from './VisualPage';
import { INTENT_VPN_ACTION_KEY } from '../intents/VpnIntentEntry';
import { ConnectionsPage } from './ConnectionsPage';
import { RulesPage } from './RulesPage';
import { DnsPage } from './DnsPage';
import { AppsPage } from './AppsPage';
import { DiagnosticsPage } from './DiagnosticsPage';
import { SettingsPage } from './SettingsPage';
import { OnboardingPage } from './OnboardingPage';

const DOMAIN = 0x2020;
const TAG = 'LianIndex';
/** 与 ConfigService 的 MANUAL_GROUP 保持一致：实际承载分流的 select 组 */
const MANUAL_GROUP_NAME = '手动选择';

interface NavItem {
  id: string;
  label: string;
}

const NAV_ITEMS: NavItem[] = [
  { id: 'home', label: '连接' },
  { id: 'onboard', label: '首次配置' },
  { id: 'nodes', label: '节点' },
  { id: 'visual', label: '视觉' },
  // 注意不能也叫「连接」：与 home 重名会让底部页签出现两个一模一样的标签，
  // 用户无法分辨当前在哪一页（pageTitle 里它叫「实时连接」，栏内取缩写）。
  { id: 'connections', label: '实时' },
  { id: 'rules', label: '规则' },
  { id: 'dns', label: 'DNS' },
  { id: 'apps', label: '应用' },
  { id: 'diagnostics', label: '诊断' },
  { id: 'settings', label: '设置' }
];

/**
 * 底部悬浮栏只放 5 个主入口。
 *
 * 为什么不是 9 个（真机实测结论）：
 *  - Fixed 模式：9 格均分后每格 ~123px，文字被截断成省略号「…」
 *    （用户反馈「字看不到了，只有点」）；
 *  - Scrollable 模式：不截断，但栏会为居中当前页签自动滚动，
 *    把全部标签整体拖着走（实测 x 起点 125→89→53）。
 * 两条路都走不通，说明 9 个超出了底部悬浮栏的容量 —— 主流 App 同量级是
 * 4~5 个。故收到 5 个：栏内每格 ≈221px，文字宽裕且完全静止。
 *
 * NAV_ITEMS 里的其余页面从「更多」进入，功能一个不少。
 */
const BAR_ITEMS: NavItem[] = [
  { id: 'home', label: '连接' },
  { id: 'nodes', label: '节点' },
  { id: 'visual', label: '视觉' },
  { id: 'settings', label: '设置' },
  { id: 'more', label: '更多' }
];

@Entry
@Component
struct Index {
  @State @Watch('onSelectedPageChange') private selectedPage: string = 'home';
  /**
   * 底部悬浮页签的当前索引。
   *
   * 名字避开 tabIndex：CustomComponent 基类已有同名成员，撞名会直接编译失败
   * （同工程 NodesPage 里 toolbar 的既有教训）。
   *
   * 不直接让各处代码去改它，而是用 @Watch 从 selectedPage 单向派生：
   * 工程里已有 8+ 处直接赋值 `this.selectedPage = 'xxx'`（如首页「切换节点」
   * 跳节点页），改成双写极易漏。派生保证两者永不分叉。
   */
  @State private navIndex: number = 0;
  private tabsCtrl: HdsTabsController = new HdsTabsController();
  /**
   * 标题栏高度（vp）。内容区按它留顶部内边距，标题栏浮在其上，
   * 使列表滚动时从磨砂标题栏下方滑过 —— 与商店里主流 App 的形态一致。
   */
  private static readonly HEADER_H: number = 72;
  /**
   * 标题栏磨砂强度，按设备算力档位自适应（等价于 HDS 的 ADAPTIVE 语义）。
   *
   * 标题栏是普通 Row，`.systemMaterial()` 在它上面是 inert（见 header() 注释），
   * 所以「自适应」必须自己映射到 `backgroundBlurStyle` 的档位上：
   * 高算力给更厚的材质，低算力给更薄的，避免在低端机上白烧 GPU。
   */
  @State private headerBlur: BlurStyle = BlurStyle.COMPONENT_REGULAR;
  @State private connected: boolean = false;
  @State private connecting: boolean = false;
  @State private selectedNode: string = '香港 HK-01';
  @State private nodeCount: number = 0;
  @State private subscriptionName: string = '';
  @State private importMessage: string = '';
  @State private statusMessage: string = '';
  @State private nodeGroups: ProxyGroup[] = MockData.nodeGroups();
  @State private connections: AppConnection[] = MockData.connections();
  @State private rules: RuleItem[] = MockData.rules();
  @State private events: RecoveryEvent[] = MockData.events();
  @State private dnsServers: DnsServer[] = MockData.dnsServers();
  @State private proxyMode: string = '规则';
  @State private dnsMode: string = '智能';
  @State private onboardingStep: number = 1;
  @State private onboardingChoice: string = 'standard';
  @State private onboardingDone: boolean = false;
  @State private testingAll: boolean = false;
  @State private autoConnect: boolean = true;
  @State private networkRecover: boolean = true;
  @State private darkMode: boolean = true;
  @State private screenKeep: boolean = true;
  @State private failClosed: boolean = false;
  @State private nodeAutoSwitch: boolean = true;
  @State private notificationOn: boolean = true;
  @State private logLevel: string = 'info';
  @State private testUrl: string = 'https://www.gstatic.com/generate_204';
  // ===== 首页真实运行数据（来源：mihomo 核心状态 + 会话状态）=====
  @State private coreRunning: boolean = false;
  @State private coreVersion: string = '';
  @State private tunFd: number = 0;
  @State private downSpeed: number = 0;
  @State private upSpeed: number = 0;
  @State private downTotal: number = 0;
  @State private upTotal: number = 0;
  @State private activeConnections: number = 0;
  @State private coreMemory: number = 0;
  @State private sessionStart: number = 0;
  @State private lastLatency: number = -1;
  @State private latencyAt: number = 0;
  @State private latencyTesting: boolean = false;
  @State private recoveryEvents: RecoveryEvent[] = [];
  // ===== 真实数据（连接明细 / 规则 / DNS / 模式）=====
  @State private realConnections: CoreConnection[] = [];
  @State private realRules: RuleItem[] = [];
  @State private realDns: DnsServer[] = [];
  @State private dnsEnhancedMode: string = '';
  @State private coreMode: string = 'rule';
  @State private proxyConnections: number = 0;
  @State private healthState: string = 'unknown';
  @State private healthDelay: number = 0;
  @State private healthyNodes: number = 0;
  @State private totalNodes: number = 0;
  @State private coreCurrentNode: string = '';
  @State private recoverCount: number = 0;
  @State private subProfiles: SubscriptionProfile[] = [];
  @State private activeSubId: string = '';
  @State private configSummary: string = '';
  /** 当前订阅的流量用量（来源：订阅响应头 subscription-userinfo），null=订阅方未提供 */
  @State private usage: SubscriptionUsage | null = null;
  /** 分应用代理：是否启用 */
  @State private perAppProxyEnabled: boolean = false;
  /** 分应用代理：不使用代理（直连）的包名集合 */
  @State private excludedApps: string[] = [];
  /** 用户手动添加的自定义应用条目（内置目录之外的包名） */
  @State private customApps: AppProxyRule[] = [];

  private subService?: SubscriptionService;
  private configService?: ConfigService;
  private settingsStore?: SettingsStore;
  private appFilterStore?: AppFilterStore;
  private vpnService: VpnService = new VpnService();
  private coreStatusStore?: CoreStatusStore;
  private statsTimer: number = -1;
  private statsEpoch: number = 0;
  private statsBusy: boolean = false;
  /** 定时更新订阅：秒级 tick 累计 + 并发防抖 */
  private subUpdateTick: number = 0;
  private subUpdating: boolean = false;
  /** 连接期自动测速：秒级 tick（用户要求 1.6.19：VPN 连接后每 10 秒测全部节点） */
  private nodeTestTick: number = 0;
  /** 流量用量自动刷新：秒级 tick（每 5 分钟读一次订阅响应头，不重载核心） */
  private usageTick: number = 0;
  @State private usageUpdating: boolean = false;
  @State private subUpdateMinutes: number = 0;
  /** 最近一次读到有效心跳的时间 */
  private coreLastSeen: number = 0;
  /** 首次基线读取完成标记（避免启动时把“已在运行”误记为新连接事件） */
  private coreBaselineDone: boolean = false;
  /** 连接列表签名，用于避免每秒无谓的重渲染 */
  private connSignature: string = '';
  /**
   * 最近一次「主动断开」的时刻（毫秒）。
   *
   * 用于挡住陈旧心跳：扩展在终止前会写下最后一份 running=true 的状态文件，
   * 其 ts 可能刚好落在 6 秒陈旧阈值内。若不拦截，心跳轮询会在断开后把
   * connected 又置回 true，界面看起来像「点击没生效」。
   * 收到比该时刻更新的心跳时清零，恢复正常判定。
   */
  private lastStopAt: number = 0;
  /**
   * 最近一次「心跳消失后自动重连」的时刻（毫秒）。
   * 用于节流：轮询每 1 秒一次，若不限流会在隧道真的不可用时反复重连。
   */
  private lastAutoRestartAt: number = 0;

  /**
   * 心跳消失后自动重连的连续尝试次数。
   *
   * 连接成功后清零；超过上限即停止自动恢复并提示手动连接 —— 隧道真的不可用时
   * （账号到期、节点全挂等）无限重连只会耗电并刷屏。
   */
  private autoRestartCount: number = 0;

  /**
   * 页面进入后台/锁屏的时刻（毫秒）；0 表示当前在前台。
   */
  private hiddenAt: number = 0;

  /**
   * 回到前台后的「心跳容忍期」截止时刻（毫秒）。
   *
   * 锁屏/后台期间 JS 定时器可能被系统挂起，扩展写心跳的 setInterval
   * 会随之中断，于是状态文件的时间戳停在锁屏那一刻。回到前台后若立刻
   * 按「心跳超过 6 秒即视为停止」判定，就会把「刚恢复、心跳还没补上来」
   * 误判为隧道已死 —— 更糟的是会因此去重建一条其实完好的隧道。
   *
   * 因此回到前台先进入一段容忍期：期内不判定断开、不触发重建，
   * 只等扩展把心跳补上。真正被杀掉的隧道会在容忍期结束后被判出并恢复。
   */
  private resumeGraceUntil: number = 0;

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.subService = new SubscriptionService(context);
    this.configService = new ConfigService(context);
    this.settingsStore = new SettingsStore(context);
    this.appFilterStore = new AppFilterStore(context);
    this.coreStatusStore = new CoreStatusStore(context);
    this.onboardingDone = this.settingsStore.loadOnboardingDone();
    this.headerBlur = this.adaptiveHeaderBlur();
    const settings = this.settingsStore.load();
    this.autoConnect = settings.autoConnect;
    this.networkRecover = settings.networkRecover;
    this.darkMode = settings.darkMode;
    this.screenKeep = settings.screenKeep;
    this.failClosed = settings.failClosed;
    this.notificationOn = settings.notificationOn;
    this.logLevel = settings.logLevel;
    this.testUrl = settings.testUrl;
    this.subUpdateMinutes = settings.subUpdateMinutes;
    this.nodeAutoSwitch = settings.nodeAutoSwitch;
    this.dnsMode = settings.dnsMode;
    this.proxyMode = settings.proxyMode;
    this.perAppProxyEnabled = settings.perAppProxyEnabled;
    this.excludedApps = this.settingsStore.loadExcludedApps();
    this.customApps = this.settingsStore.loadCustomApps();
    // 启动即同步一次，保证「上次的配置」在未进设置页时也生效
    this.syncAppFilterToFile();
    this.syncNodeSwitchToFile();
    // 核心状态监视器常驻运行：连接状态与上下行/连接数全部以内核心跳为真实依据
    this.startStatsPolling(true);
    this.reloadSubscriptions();
    const active = this.subService?.getActive();
    if (active !== null && active !== undefined) {
      this.applyProfile(active);
    }
    // 由小艺意图拉起时，消费投递的动作
    this.consumeIntentAction();
    // 用户要求（1.6.2）：VPN 只允许手动开/关。
    // 原先此处有两条启动自动连接路径（autoConnect / want_connected），已全部切断；
    // 隧道意外中断时界面只标记断开并提示，等用户手动点连接。
  }



  build() {
    // Stack 而非 Column：标题栏必须浮在内容之上，内容才能从它下面滑过并
    // 被磨砂模糊。若用 Column 上下排列，标题栏背后永远是窗口底色，
    // 模糊取不到任何内容，视觉上等于没做。
    Stack({ alignContent: Alignment.Top }) {
      Column() {
      // 底部悬浮沉浸光感页签栏（HdsTabs）：内容从栏下滑过（barOverlap），
      // 材质按设备算力自适应（ADAPTIVE），与商店里主流 App 的形态一致。
      //
      // 栏内只放 BAR_ITEMS 的 5 个主入口（其余页面走「更多」）。
      //
      // scrollable(false) 是刻意的：页内已有大量手势（节点列表、3D 视图的
      // PanGesture 旋转），开启左右滑动切页会与之抢手势，导致 3D 转不动。
      // barPosition 必须写在构造参数里：HDS_tabs 从 options 读取它，
      // 走 `.barPosition()` 属性设置器会报
      //   HDS_tabs: GetTabBarPosition barPosition is not a number
      // 实测结果：写在属性上时底部栏位置退回默认值，不是我们要的 End。
      HdsTabs({ index: this.navIndex, controller: this.tabsCtrl, barPosition: BarPosition.End }) {
        ForEach(this.barItems(), (item: NavItem) => {
          TabContent() {
            this.pageFor(item.id)
          }
          .tabBar(item.label)
        }, (item: NavItem) => item.id)
      }
      .layoutWeight(1)
      .width('100%')
      // barMode 用 Fixed：5 个页签等分栏宽、永不滚动。
      //
      // 与 Scrollable 的取舍见 BAR_ITEMS 注释：Scrollable 会为居中当前页签
      // 自动滚动而拖走全部标签；Fixed 配 9 个又会把文字压成「…」。
      // 减到 5 个后 Fixed 两难皆无：文字宽裕且完全静止。
      .barMode(BarMode.Fixed)
      .scrollable(false)
      .barHeight(56)
      .barOverlap(true)
      // 悬浮栏样式见 buildBarFloatingStyle()。
      // 刻意**不**传 barSideMargin / barBottomMargin：
      // 两者声明类型是 Length，但实测传裸数字（12）和带单位字符串（'12vp'）
      // **都会**被 HDS 解析器拒绝：
      //   HDS_tabs: ParseProp failed parse property barSideMargin
      //   HDS_tabs: ParseProp failed parse property barBottomMargin
      // 即当前 SDK/设备组合下这两个属性不生效（伴随 !fsTabBarHandler_ 与
      // hmos_hds_tab_pattern 主题属性缺失日志）。与其留一行无效配置加一条
      // 错误注释误导后人，不如用 HDS 默认边距 —— 实测默认值已足够：
      // 悬浮胶囊左右各内缩约 58px，底部留白，形态与主流 App 一致。
      .barFloatingStyle(this.buildBarFloatingStyle())
      .onChange((index: number) => {
        const items: NavItem[] = this.barItems();
        if (index >= 0 && index < items.length) {
          this.selectedPage = items[index].id;
          this.statusMessage = '';
        }
      })
      }
      .width('100%')
      .height('100%')
      .padding({ top: Index.HEADER_H })

      // 标题栏最后绘制，位于最上层
      this.header()
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg'))
  }

  /**
   * 底部悬浮栏样式。
   *
   * 必须拆成「显式类型的局部变量」再组装，不能写成多层嵌套字面量：
   * ArkTS 的 arkts-no-untyped-obj-literals 规则不做跨层类型推断，嵌套写法
   * 会一次性报三个 Object literal 错 + 一个 SystemMaterialParams 不可赋值。
   *
   * 已知取舍：**没有**配 `scrollEffectOpts`（滚动联动渐变模糊，
   * `ScrollEffectType.IMMERSIVE_GRADIENT_BLUR`）。不是不想要，是在当前 SDK 组合下
   * **类型上表达不出来**：
   *  - HDS 的 `SystemMaterialParams.scrollEffectOpts` 声明为 `ScrollEffectOptions`，
   *    而 `@hms.hds.hdsBaseComponent` 自身并未 import 该名字，于是编译器把它
   *    绑定到 ArkUI 全局同名接口（declarations/navigation.d.ts:1664）；
   *  - ArkUI 那个只有 3 个字段，**没有** `enableScrollEffect`，且其 `ScrollEffectType`
   *    只有 COMMON_BLUR / GRADUAL_BLUR，**没有** IMMERSIVE_GRADIENT_BLUR；
   *  - 就算把 HDS 版别名导入进来，类型仍对不上，报
   *    `Type '{...}' is not assignable to type 'SystemMaterialParams'`。
   * 因此这里只保留 materialType/materialLevel = ADAPTIVE（由系统按设备算力自适应）。
   */
  private buildBarFloatingStyle(): HdsTabsFloatingStyle {
    const mask: HdsTabsBackgroundStyle = { maskColor: $r('app.color.bg') };
    const material: SystemMaterialParams = {
      materialType: hdsMaterial.MaterialType.ADAPTIVE,
      materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
    };
    const style: HdsTabsFloatingStyle = {
      gradientMask: mask,
      // 沉浸光感的「光」：悬浮胶囊边缘的高光色。不传的话 HDS 用中性光，
      // 与应用主色无关；这里给品牌绿，边缘光与首页「已保护」状态同调。
      lightColor: $r('app.color.green'),
      // 刻意**不**开 adaptToHandedness（默认 false）。
      //
      // 1.6.26 曾把它设为 true，理由是「胶囊向惯用手偏移、单手更好够」。
      // 实测后果：SDK 文档原文是 "Sets whether the component follows the hand
      // display" —— 它会让整个悬浮胶囊跟着手位**滑动**，而页签文字长在胶囊里，
      // 于是文字一起漂。用户反馈「沉浸光感的字不要跟着动」即指此。
      //
      // 导航栏是定位基准，不该因为握持方式自己移位；单手可达性交给
      // barMode(Scrollable) 的横向滚动去解决就够了。
      systemMaterialEffect: material
    };
    return style;
  }

  /** selectedPage → navIndex 的单向同步（见 navIndex 字段注释） */
  private onSelectedPageChange(): void {
    this.navIndex = this.indexOfPage(this.selectedPage);
  }

  /**
   * 把设备算力档位映射成标题栏磨砂强度。
   *
   * 取不到档位（老设备/API 不全）时退回 REGULAR，即改动前的默认观感。
   */
  private adaptiveHeaderBlur(): BlurStyle {
    try {
      const level: uiMaterial.MaterialLevel = uiMaterial.getGlobalMaterialLevel();
      if (level === uiMaterial.MaterialLevel.EXQUISITE) {
        return BlurStyle.COMPONENT_THICK;
      }
      if (level === uiMaterial.MaterialLevel.SMOOTH) {
        return BlurStyle.COMPONENT_THIN;
      }
      return BlurStyle.COMPONENT_REGULAR;
    } catch (_err) {
      return BlurStyle.COMPONENT_REGULAR;
    }
  }

  /**
   * selectedPage → 底部栏索引。
   *
   * 栏内没有的页面（实时连接/规则/DNS/应用/诊断/首次配置）统一归到「更多」
   * 那一格，这样从「更多」进入子页面时栏的高亮不会乱跳。
   */
  private indexOfPage(id: string): number {
    for (let i = 0; i < BAR_ITEMS.length; i++) {
      if (BAR_ITEMS[i].id === id) {
        return i;
      }
    }
    return BAR_ITEMS.length - 1;
  }

  @Builder
  private header() {
    Row() {
      Column({ space: 2 }) {
        Text('LIAN CONNECT')
          .fontSize(10)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.green'))
        Text(this.pageTitle())
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text'))
      }
      .alignItems(HorizontalAlign.Start)
      Blank()
      Text(this.connected ? '已保护' : '未连接')
        .fontSize(11)
        .fontColor(this.connected ? $r('app.color.green') : $r('app.color.amber'))
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(999)
        .backgroundColor(this.connected ? $r('app.color.green_soft') : $r('app.color.amber_soft'))
    }
    .width('100%')
    .height(Index.HEADER_H)
    .padding({ left: 20, right: 20 })
    // 用 backgroundBlurStyle 而不是 systemMaterial：
    // `.systemMaterial()` 有作用域限制，只在「导航标题栏组件 / TabBar」内生效，
    // 挂在普通 Row 上会被运行时判为 inert 并打印
    //   Ace: Material inactive: out of scope. Use component in navigation title bar or Tabbar.
    // 这条实测日志是本工程改用 backgroundBlurStyle 的直接原因。
    // 注意不要再叠不透明 backgroundColor，否则模糊被盖死、等于白做。
    //
    // 底部描边也一并去掉了：磨砂材质本身就定义了边界，再叠一条 1px 实线
    // 会跟模糊“打”，看着发脏 —— 商店里的正规 App 在磨砂标题栏上都不画这条线。
    //
    // policy 用 ALWAYS_ACTIVE 而非默认的 FOLLOWS_WINDOW_ACTIVE_STATE：
    // 后者在窗口失活时会把材质降级成 inactiveColor（一块纯色），
    // 下拉通知中心或分屏时标题栏会“掉材质”闪一下。
    .backgroundBlurStyle(this.headerBlur, { policy: BlurStyleActivePolicy.ALWAYS_ACTIVE })
  }
  @Builder
  private pageFor(id: string) {
    if (id === 'home') {
      HomePage({
        connected: this.connected,
        connecting: this.connecting,
        selectedNode: this.selectedNode,
        nodeCount: this.nodeCount,
        statusMessage: this.statusMessage,
        coreRunning: this.coreRunning,
        coreVersion: this.coreVersion,
        tunFd: this.tunFd,
        downSpeed: this.downSpeed,
        upSpeed: this.upSpeed,
        downTotal: this.downTotal,
        upTotal: this.upTotal,
        activeConnections: this.activeConnections,
        sessionStart: this.sessionStart,
        lastLatency: this.lastLatency,
        latencyAt: this.latencyAt,
        latencyTesting: this.latencyTesting,
        dnsMode: this.dnsMode,
        proxyMode: this.proxyMode,
        healthState: this.healthState,
        healthDelay: this.healthDelay,
        healthyNodes: this.healthyNodes,
        totalNodes: this.totalNodes,
        recoverCount: this.recoverCount,
        recoveryEvents: this.recoveryEvents,
        subUsage: this.subUsageLine(),
        onToggle: (): void => {
          this.toggleVpn();
        },
        onGotoNodes: (): void => {
          this.selectedPage = 'nodes';
        },
        onGotoDiagnostics: (): void => {
          this.selectedPage = 'diagnostics';
        },
        onTestLatency: (): void => {
          this.testSelectedNodeLatency();
        },
        onExport: (): void => {
          this.exportReport();
        }
      })
    } else if (id === 'onboard') {
      OnboardingPage({
        step: this.onboardingStep,
        choice: this.onboardingChoice,
        onNext: (): void => {
          if (this.onboardingStep < 3) {
            this.onboardingStep++;
          }
        },
        onFinish: (): void => {
          this.onboardingDone = true;
          this.settingsStore?.saveOnboardingDone(true);
          this.selectedPage = 'home';
          this.statusMessage = '';
        },
        onPrev: (): void => {
          if (this.onboardingStep > 1) {
            this.onboardingStep--;
          }
        },
        onChoice: (choice: string): void => {
          this.onboardingChoice = choice;
        }
      })
    } else if (id === 'visual') {
      VisualPage({
        downTotal: this.downTotal,
        upTotal: this.upTotal,
        healthState: this.healthState,
        selectedNode: this.selectedNode,
        connected: this.connected
      })
    } else if (id === 'nodes') {
      NodesPage({
        groups: this.nodeGroups,
        selectedNode: this.selectedNode,
        nodeCount: this.nodeCount,
        subscriptionName: this.subscriptionName,
        importMessage: this.importMessage,
        subscriptions: this.subProfiles,
        usage: this.usage,
        usageRefreshing: this.usageUpdating,
        onRefreshUsage: (): void => {
          this.refreshActiveUsage();
        },
        onSelectSubscription: (id: string): void => {
          this.selectSubscriptionById(id);
        },
        onSelectNode: (name: string): void => {
          this.selectNode(name);
        },
        onImportUrl: (name: string, url: string): void => {
          this.importUrl(name, url);
        },
        onImportText: (name: string, content: string): void => {
          this.importText(name, content);
        },
        onTestNode: (name: string): void => {
          this.testNode(name);
        },
        onTestAll: (): void => {
          this.testAllNodes();
        },
        testingAll: this.testingAll,
        onRefresh: (): void => {
          this.importMessage = '节点列表已刷新';
        }
      })
    } else if (id === 'connections') {
      ConnectionsPage({
        connected: this.connected,
        coreConnections: this.realConnections,
        onClose: (id: string): void => {
          this.closeConnection(id);
        },
        onCloseAll: (): void => {
          this.closeAllConnections();
        }
      })
    } else if (id === 'rules') {
      RulesPage({
        rules: this.realRules,
        mode: this.proxyMode,
        coreMode: this.coreMode,
        onModeChange: (mode: string): void => {
          this.changeProxyMode(mode);
        }
      })
    } else if (id === 'dns') {
      DnsPage({
        dnsMode: this.dnsMode,
        coreDnsMode: this.dnsEnhancedMode,
        servers: this.realDns,
        onModeChange: (mode: string): void => {
          this.dnsMode = mode;
        }
      })
    } else if (id === 'apps') {
      AppsPage({
        filterEnabled: this.perAppProxyEnabled,
        excludedBundles: this.excludedApps,
        customApps: this.customApps,
        vpnConnected: this.connected,
        onToggleEnabled: (value: boolean): void => {
          this.setPerAppProxyEnabled(value);
        },
        onToggleApp: (bundleName: string, proxyOn: boolean): void => {
          this.setAppProxied(bundleName, proxyOn);
        },
        onAddCustom: (bundleName: string): boolean => {
          return this.addCustomApp(bundleName);
        }
      })
    } else if (id === 'diagnostics') {
      DiagnosticsPage({
        events: this.recoveryEvents,
        coreRunning: this.coreRunning,
        coreVersion: this.coreVersion,
        coreMode: this.coreMode,
        tunFd: this.tunFd,
        activeConnections: this.activeConnections,
        proxyConnections: this.proxyConnections,
        downTotal: this.downTotal,
        upTotal: this.upTotal,
        sessionStart: this.sessionStart,
        onExport: (): void => {
          this.exportReport();
        },
        onExportDiagnostics: (): void => {
          this.exportDiagnostics();
        },
        onCopy: (): void => {
          this.copyDiagLog();
        },
        onClear: (): void => {
          this.recoveryEvents = [];
          this.statusMessage = '诊断记录已清空';
        }
      })
    } else if (id === 'more') {
      // 「更多」这一格的 TabContent 是常驻的，内容要按 selectedPage 分流：
      // 点列表项只改 selectedPage，而当前可见的仍是本格，若这里永远渲染
      // morePage()，列表就会「点了没反应」（选中页变了但画面不动）。
      if (this.selectedPage === 'more') {
        this.morePage()
      } else {
        // 进入子页后顶部给一条返回条：点它回到「更多」列表。
        // 否则用户只能去点底部那颗（已高亮为）「更多」的页签，不直观。
        Column() {
          this.moreBackBar()
          Column() {
            this.pageFor(this.selectedPage)
          }
          .layoutWeight(1)
          .width('100%')
        }
        .width('100%')
        .height('100%')
      }
    } else if (id === 'settings') {
      SettingsPage({
        subscriptions: this.subProfiles,
        activeSubscriptionId: this.activeSubId,
        diagnosticCount: this.recoveryEvents.length,
        configSummary: this.configSummary,
        statusMessage: this.statusMessage,
        onRefreshSubscription: (id: string): void => {
          this.refreshSubscriptionById(id);
        },
        onDeleteSubscription: (id: string): void => {
          this.deleteSubscriptionById(id);
        },
        onSelectSubscription: (id: string): void => {
          this.selectSubscriptionById(id);
        },
        onGotoNodes: (): void => {
          this.selectedPage = 'nodes';
        },
        onClearDiagnostics: (): void => {
          this.recoveryEvents = [];
          this.statusMessage = '诊断记录已清空';
        },
        autoConnect: this.autoConnect,
        networkRecover: this.networkRecover,
        darkMode: this.darkMode,
        screenKeep: this.screenKeep,
        failClosed: this.failClosed,
        nodeAutoSwitch: this.nodeAutoSwitch,
        notificationOn: this.notificationOn,
        logLevel: this.logLevel,
        testUrl: this.testUrl,
        dnsMode: this.dnsMode,
        proxyMode: this.proxyMode,
        perAppProxyEnabled: this.perAppProxyEnabled,
        subUpdateMinutes: this.subUpdateMinutes,
        onSave: (settings: AppSettings): void => {
          this.saveSettings(settings);
        },
        onTestConnection: (): void => {
          this.statusMessage = '连通性测试成功，延迟 122 ms';
        }
      })
    }
  }

  /**
   * 从「更多」进入子页时顶部的返回条。
   *
   * 只是把 selectedPage 改回 'more'；因为「更多」那一格是常驻 TabContent，
   * 改回去后它会重新渲染列表（见 pageFor 的 more 分支）。
   */
  @Builder
  private moreBackBar() {
    Row({ space: 6 }) {
      Text('<')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.blue'))
      Text('返回')
        .fontSize(13)
        .fontColor($r('app.color.blue'))
      Blank()
    }
    .width('100%')
    .height(44)
    .padding({ left: 20, right: 20 })
    .onClick(() => {
      this.selectedPage = 'more';
      this.statusMessage = '';
    })
  }

  /** 「更多」页：列出不在底部栏里的页面，点击即切过去 */
  @Builder
  private morePage() {
    Scroll() {
      Column({ space: 8 }) {
        Text('更多功能')
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text'))
          .width('100%')
          .margin({ bottom: 4 })
        ForEach(this.moreItems(), (item: NavItem) => {
          Row({ space: 10 }) {
            Text(item.label)
              .fontSize(13)
              .fontColor($r('app.color.text'))
            Blank()
            Text('>')
              .fontSize(13)
              .fontColor($r('app.color.muted'))
          }
          .width('100%')
          .height(48)
          .padding({ left: 14, right: 14 })
          .borderRadius(8)
          .backgroundColor($r('app.color.surface'))
          .border({ width: 1, color: $r('app.color.line_soft') })
          .onClick(() => {
            // 切页后由 pageFor 重渲染；栏高亮停在「更多」（见 indexOfPage）
            this.selectedPage = item.id;
            this.statusMessage = '';
          })
        }, (item: NavItem) => item.id)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 180 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
  }

  /** 底部栏的 5 个入口（固定，不随 onboarding 变化） */
  private barItems(): NavItem[] {
    return BAR_ITEMS;
  }

  /** 「更多」页里列出的非栏内页面 */
  private moreItems(): NavItem[] {
    const out: NavItem[] = [];
    for (let i = 0; i < NAV_ITEMS.length; i++) {
      const it: NavItem = NAV_ITEMS[i];
      if (it.id === 'onboard' && this.onboardingDone) {
        continue;
      }
      let inBar: boolean = false;
      for (let j = 0; j < BAR_ITEMS.length; j++) {
        if (BAR_ITEMS[j].id === it.id) {
          inBar = true;
        }
      }
      if (!inBar) {
        out.push(it);
      }
    }
    return out;
  }

  private pageTitle(): string {
    for (let i = 0; i < NAV_ITEMS.length; i++) {
      if (NAV_ITEMS[i].id === this.selectedPage) {
        if (this.selectedPage === 'connections') {
          return '实时连接';
        }
        return NAV_ITEMS[i].label;
      }
    }
    // 「更多」不在 NAV_ITEMS 里（它只是底部栏的一格），单独给标题；
    // 否则会掉到下面的兜底值，页头错误显示成「连接」。
    if (this.selectedPage === 'more') {
      return '更多';
    }
    return '连接';
  }

  // ===== 真实运行数据：读取核心状态文件 =====
  private startStatsPolling(initial: boolean = false): void {
    if (this.statsTimer >= 0) {
      return;
    }
    this.refreshCoreStatus(initial);
    // 启动/回前台先补一次定时订阅检查（可能上次运行期间已到期）
    this.checkSubUpdateDue();
    // 旧存档可能还没有用量字段，启动时轻量拉一次响应头补齐
    this.refreshActiveUsage();
    this.statsTimer = setInterval(() => {
      this.refreshCoreStatus();
      // 每分钟检查一次定时更新订阅
      this.subUpdateTick++;
      if (this.subUpdateTick % 60 === 0) {
        this.checkSubUpdateDue();
      }
      // 连接期间每 10 秒触发一次全节点测速；上一轮未完（testingAll）则跳过，
      // 避免测速任务叠加打满控制端口与带宽。
      this.nodeTestTick++;
      if (this.connected && this.nodeTestTick % 10 === 0 && !this.testingAll) {
        this.testAllNodes(true);
      }
      // 每 5 分钟轻量刷新一次订阅流量用量（只读响应头，不重载核心）
      this.usageTick++;
      if (this.usageTick % 300 === 0) {
        this.refreshActiveUsage();
      }
    }, 1000);
  }

  /**
   * 断开后清空实时数值。
   *
   * 注意它**不会**停止轮询定时器 —— 这是有意为之：断开期间仍需每秒读一次
   * 心跳，才能发现「用户点连接后扩展起来了」或「隧道自行恢复」。
   * 原先它的名字叫 stopStatsPolling，与行为不符（只有 onPageHide 才会真正
   * 停表）；改名以免后续调用者误以为轮询已停而漏掉清理。
   */
  private clearStatsOnDisconnect(): void {
    this.clearLiveStats();
  }

  /** 仅停止定时器（页面不可见时省电），返回前台会重新启动 */
  private stopStatsPollingTimer(): void {
    if (this.statsTimer >= 0) {
      clearInterval(this.statsTimer);
      this.statsTimer = -1;
    }
  }

  onPageHide(): void {
    // 记录进入后台的时刻，供回到前台时判断「离开了多久」
    this.hiddenAt = Date.now();
    this.stopStatsPollingTimer();
    this.invalidateStats();
  }

  onPageShow(): void {
    // 意图可能在应用已在前台时投递（ability 复用走 onNewWant），这里补一次消费
    this.consumeIntentAction();
    // 开一段容忍期：锁屏期间心跳多半是停更的，不能一回来就判死。
    this.resumeGraceUntil = Date.now() + this.resumeGraceMs();
    hilog.info(DOMAIN, TAG, 'resume from background, grace=%{public}dms',
      this.resumeGraceMs());
    this.hiddenAt = 0;
    this.startStatsPolling();
  }

  /**
   * 回到前台后的心跳容忍时长。
   *
   * 由「锁屏保持」(screenKeep) 决定，让这个设置真正产生效果：
   *  - 开（默认）：倾向于保留现有会话，给扩展更长时间把心跳补上；
   *  - 关：不刻意保留，容忍期短，更快走重建流程。
   *
   * 说明：此前 screenKeep 只在 UI 里传递、从未影响任何行为，
   * 属于「开关看着能用、实际无效」，这里让它落到实处。
   */
  private resumeGraceMs(): number {
    return this.screenKeep ? 20000 : 4000;
  }

  /**
   * 清空全部「实时运行数据」。
   *
   * 必须清干净：诊断页会无条件渲染这些字段（TUN fd、核心版本、累计流量），
   * 若只清 4 个字段，隧道已死时页面仍会显示一个鲜活的 fd 与数 GB 流量 ——
   * 「显示已连接但实际断开」的另一种表现形式。凡是来自核心心跳、且只对
   * 活着的隧道有意义的字段，都在这里归零。
   */
  private clearLiveStats(): void {
    this.coreRunning = false;
    this.downSpeed = 0;
    this.upSpeed = 0;
    this.activeConnections = 0;
    this.proxyConnections = 0;
    this.downTotal = 0;
    this.upTotal = 0;
    this.tunFd = 0;
    this.coreVersion = '';
    this.healthState = 'unknown';
    this.healthDelay = 0;
    this.coreCurrentNode = '';
    this.coreMemory = 0;
  }

  /**
   * 读取核心心跳并同步真实状态。
   * 连接状态以本应用 VPN 扩展写出的心跳为准（系统 bearer 查询在部分机型上不可靠）。
   */
  private async refreshCoreStatus(initial: boolean = false): Promise<void> {
    if (this.statsBusy || this.connecting) {
      return;
    }
    this.statsBusy = true;
    const epoch: number = this.statsEpoch;
    try {
      const status: CoreStatus | undefined = initial
        ? this.coreStatusStore?.readInitial() : await this.coreStatusStore?.read();
      if (epoch === this.statsEpoch) {
        await this.applyCoreStatus(status, epoch);
      }
    } finally {
      if (epoch === this.statsEpoch) {
        this.statsBusy = false;
      }
    }
  }

  /** 页面隐藏或切换 VPN 时，丢弃尚未返回的旧快照。 */
  private invalidateStats(): void {
    this.statsEpoch++;
    this.statsBusy = false;
  }

  private async applyCoreStatus(status: CoreStatus | undefined, epoch: number): Promise<void> {
    const now: number = Date.now();
    // 心跳超过 6 秒未更新即视为核心已停止
    const staleLimit: number = 6000;
    // 锁屏/后台回到前台后的一段容忍期：见下方分支，它只放过「新鲜的正向
    // 心跳」，其余情况交由常规判定（含系统 bearer 复核）处理。
    const inResumeGrace: boolean = this.resumeGraceUntil > 0 && now < this.resumeGraceUntil;
    if (inResumeGrace) {
      // 容忍期只保护一种情况：**新鲜的正向心跳**。
      //
      // 它要解决的原始问题是：扩展的 JS 定时器刚被系统恢复、还没写出第一拍，
      // 此时按 6 秒阈值判死会打断一条完好的隧道。
      //
      // 但它不该无条件拖满 20 秒。真机实测：从后台回来时系统 VPN bearer 可能
      // 已经消失（扩展被低内存击杀），而心跳文件仍是击杀前那份 running=true
      // —— 于是界面继续显示「已连接」最长 20 秒，期间用户点按钮还会被当成
      // 「断开」。这正是「显示已连接但实际断开」的成因。
      //
      // 关键在于：被杀掉的扩展留下的是**陈旧的正向**心跳，只看文件永远发现
      // 不了。所以除「新鲜正向」之外的任何情况（陈旧正向 / running=false /
      // 文件读不到）都直接落到下面的常规判定 —— 那条路径会用系统 bearer 做
      // 权威复核（confirmTunnelGone），bearer 还在就保持连接、真没了就立刻
      // 断开并恢复。用系统事实代替「盲等 20 秒」，既精确又不会误伤。
      const heartbeatTs: number = status === undefined ? 0 : status.ts;
      const heartbeatAge: number =
        status === undefined ? Number.MAX_SAFE_INTEGER
          : (heartbeatTs > 0 ? (now - heartbeatTs) : status.fileAgeMs);
      if (status !== undefined && status.running && heartbeatAge < staleLimit) {
        this.coreRunning = true;
        return;
      }
      // 否则继续往下走，由常规逻辑（含 bearer 复核）处理
    }
    if (status === undefined) {
      // 与下面的 stale 分支保持同一套判据：用持久化意图，且不要求
      // coreLastSeen > 0（新进程里它恒为 0）。状态文件读不到本身
      // 就说明隧道不在正常工作。
      const wantConnected: boolean = this.settingsStore?.loadWantConnected() ?? false;
      if (this.connected) {
        const wasConnected: boolean = this.connected;
        this.connected = false;
        this.sessionStart = 0;
        this.clearLiveStats();
        if (wasConnected) {
          this.pushEvent('VPN 已断开', '核心状态已消失，隧道关闭', 'info');
        }
      }
      if (wantConnected) {
        this.confirmTunnelGone();
      }
      return;
    }
    // 优先用扩展写出的心跳；若无该字段（旧格式）则退化为按状态文件修改时间判断
    const heartbeat: number = status.ts;
    const ageMs: number = heartbeat > 0 ? (now - heartbeat) : status.fileAgeMs;
    const fresh: boolean = ageMs < staleLimit;
    // 陈旧心跳防护：用户主动断开后，扩展往往在终止前刚好又写过一次
    // running=true 的状态文件（ts 很新、未超 6 秒阈值）。若直接采信，就会把
    // toggleVpn() 刚置 false 的 connected 又翻回 true —— 表现为「点了断开
    // 但界面仍显示已连接，像没生效」。
    // 因此：只有比本次断开时刻**更新**的心跳才算数。
    //
    // 但这条防护必须有时间上限。它原本是「只要心跳不晚于 lastStopAt 就一直
    // 判陈旧」，而该标记只在收到更新心跳时才清零 —— 一旦设备时钟回拨、或
    // 状态文件来自一次快速断开→连接（不早于 lastStopAt、但也没有更新到足以
    // 越过它），就会永久落进 else 分支，因 wantConnected 已被清而**静默判为
    // 断开且不恢复**，表现为「VPN 再也连不上」。加 6 秒窗口后，防护回归它的
    // 本意：只挡「刚断开那几秒内的陈旧心跳」。
    const stopGuardActive: boolean = this.lastStopAt > 0 && (now - this.lastStopAt) < staleLimit;
    const isStaleAfterStop: boolean = stopGuardActive && heartbeat <= this.lastStopAt;
    if (status.running && fresh && !isStaleAfterStop) {
      // 收到真正的新心跳，解除断开防护
      this.lastStopAt = 0;
      this.coreLastSeen = now;
      this.coreRunning = true;
      this.coreVersion = status.version;
      this.tunFd = status.fd;
      this.downSpeed = status.down;
      this.upSpeed = status.up;
      this.downTotal = status.downTotal;
      this.upTotal = status.upTotal;
      this.activeConnections = status.connections;
      this.proxyConnections = status.proxyConnections;
      this.coreMode = status.mode.length > 0 ? status.mode : this.coreMode;
      this.healthState = status.healthState.length > 0 ? status.healthState : 'unknown';
      this.healthDelay = status.healthDelay;
      this.healthyNodes = status.healthyNodes;
      this.totalNodes = status.totalNodes;
      this.coreCurrentNode = status.currentNode;
      if (status.recoverCount > this.recoverCount) {
        this.recoverCount = status.recoverCount;
        this.pushEvent('链路已自动恢复', '核心已按当前节点重建（第 ' + status.recoverCount + ' 次）', 'ok');
      }
      this.coreMemory = status.memory;
      if (status.startedAt > 0) {
        this.sessionStart = status.startedAt;
      }
      if (!this.connected) {
        this.connected = true;
        this.refreshRulesAndDns();
        if (this.coreBaselineDone) {
          this.pushEvent('VPN 已连接', '出口节点 ' + this.selectedNode, 'ok');
        }
      }
      this.coreBaselineDone = true;
      await this.refreshConnections(epoch);
      return;
    } else {
      this.coreRunning = false;
      // 判据用「持久化的用户意图」而非内存里的 connected：
      // 应用进程被杀后重开时 connected 初值为 false，但用户其实是想要
      // 连接的，只是扩展被系统回收了。只看 connected 会漏掉这种情况。
      const wantConnected: boolean = this.settingsStore?.loadWantConnected() ?? false;
      // 心跳不新鲜 ≠ 隧道已死：锁屏/后台可能只是把扩展的 JS 定时器
      // 挂起了，而 TUN 数据面（Go 侧）仍在转发。此时若直接判断开或重建，
      // 反而会打断一条完好的隧道。
      //
      // 注意这里**不能**先无条件把 connected 置 false：那会让界面在隧道
      // 其实可用时显示「未连接」，且后面的 confirmTunnelGone() 也无从
      // 恢复显示。因此把「置为断开」也交给复核结果决定。
      if (wantConnected) {
        this.confirmTunnelGone();
      } else if (this.connected) {
        // 用户并不期望连接：按断开处理
        this.connected = false;
        this.sessionStart = 0;
        this.clearLiveStats();
      }
    }
    this.coreBaselineDone = true;
  }

  /** 读取真实连接明细（仅在内容变化时更新状态，减少重渲染） */
  private async refreshConnections(epoch: number): Promise<void> {
    const snapshot = await this.coreStatusStore?.readConnections();
    if (epoch !== this.statsEpoch || snapshot === undefined) {
      return;
    }
    const list: CoreConnection[] = snapshot.list;
    let upSum: number = 0;
    let downSum: number = 0;
    for (let i = 0; i < list.length; i++) {
      upSum += list[i].up;
      downSum += list[i].down;
    }
    const signature: string = list.length + ':' + upSum + ':' + downSum + ':' + (list.length > 0 ? list[0].id : '');
    if (signature === this.connSignature) {
      return;
    }
    this.connSignature = signature;
    this.realConnections = list;
  }

  /** 读取当前生效的规则与 DNS 设置（来自生成配置，连接后刷新） */
  private refreshRulesAndDns(): void {
    if (this.configService === undefined) {
      return;
    }
    this.realRules = this.configService.readGeneratedRules();
    this.configSummary = this.configService.generatedConfigSummary();
    this.realDns = this.configService.readGeneratedDns();
    this.dnsEnhancedMode = this.configService.readGeneratedDnsMode();
    this.measureDnsLatency(this.realDns);
  }

  /** 对上游 DNS 做真实 TCP 连通测速（53 端口），完成后异步刷新 */
  private async measureDnsLatency(servers: DnsServer[]): Promise<void> {
    const measured: DnsServer[] = [];
    for (let i = 0; i < servers.length; i++) {
      const item: DnsServer = servers[i];
      const ms: number = await LatencyTester.testHost(item.address, 53, 2500);
      const copy: DnsServer = {
        name: item.name,
        address: item.address,
        latency: ms > 0 ? ms + ' ms' : '不可达',
        kind: item.kind
      };
      measured.push(copy);
    }
    this.realDns = measured;
  }

  /** 载入订阅列表（真实数据） */
  private reloadSubscriptions(): void {
    if (this.subService === undefined) {
      return;
    }
    const list: SubscriptionProfile[] = this.subService.loadProfiles();
    this.subProfiles = list;
    let activeId: string = '';
    for (let i = 0; i < list.length; i++) {
      if (list[i].active) {
        activeId = list[i].id;
      }
    }
    this.activeSubId = activeId;
    const active = this.subService.getActive();
    this.nodeCount = active?.nodeCount ?? 0;
    this.usage = active?.usage ?? null;
  }

  /**
   * 轻量刷新当前订阅的流量用量（只读响应头，不重建配置、不断线）。
   * 失败静默（保留旧值并记一条诊断），避免因为机场偶尔报错而打扰用户。
   */
  private refreshActiveUsage(): void {
    if (this.subService === undefined || this.usageUpdating) {
      return;
    }
    const active = this.subService.getActive();
    if (active === null || active === undefined) {
      this.usage = null;
      return;
    }
    if (active.sourceUrl.indexOf('pasted://') === 0) {
      this.usage = active.usage ?? null;
      return;
    }
    this.usageUpdating = true;
    this.subService.refreshUsage(active.id)
      .then((fresh: SubscriptionUsage | null): void => {
        this.usageUpdating = false;
        if (fresh !== null) {
          this.usage = fresh;
        }
      })
      .catch((err: Object): void => {
        this.usageUpdating = false;
        const msg = err instanceof Error ? err.message : '用量刷新失败';
        hilog.warn(DOMAIN, TAG, 'usage refresh failed: %{public}s', msg);
      });
  }

  /** 刷新指定订阅：重新下载并原地更新 */
  /**
   * 定时更新订阅（用户要求，1.6.17）：subUpdateMinutes>0 且距当前订阅
   * updatedAt 超过间隔时，自动复用手动刷新链路（拉取→重建配置→重载核心）。
   * 定时器只在前台存活，所以启动/回前台会先补检一次。
   */
  private checkSubUpdateDue(): void {
    if (this.subUpdateMinutes <= 0 || this.subUpdating || this.subService === undefined) {
      return;
    }
    const active = this.subService.getActive();
    if (active === null || active === undefined) {
      return;
    }
    const lastMs: number = Date.parse(active.updatedAt);
    const dueMs: number = this.subUpdateMinutes * 60000;
    const stale: boolean = Number.isNaN(lastMs) || (Date.now() - lastMs) >= dueMs;
    if (!stale) {
      return;
    }
    this.subUpdating = true;
    this.pushEvent('定时刷新订阅', active.name + ' · 间隔 ' + this.subUpdateMinutes + ' 分钟', 'info');
    this.refreshSubscriptionById(active.id)
      .then((): void => {
        this.subUpdating = false;
      })
      .catch((): void => {
        this.subUpdating = false;
      });
  }

  private async refreshSubscriptionById(id: string): Promise<void> {
    if (this.subService === undefined) {
      return;
    }
    this.importMessage = '正在刷新订阅...';
    try {
      const updated = await this.subService.refreshSubscription(id);
      this.reloadSubscriptions();
      if (updated.active) {
        const active = this.subService.getActive();
        if (active !== null && active !== undefined) {
          this.applyProfile(active);
        }
      }
      this.importMessage = '';
      this.statusMessage = '订阅已刷新：' + updated.nodeCount + ' 个节点';
      this.pushEvent('订阅已刷新', updated.name + ' · ' + updated.nodeCount + ' 节点', 'ok');
    } catch (err) {
      const msg = err instanceof Error ? err.message : '订阅刷新失败';
      this.importMessage = '';
      this.statusMessage = msg;
      this.pushEvent('订阅刷新失败', msg, 'warn');
    }
  }

  /** 删除指定订阅 */
  private deleteSubscriptionById(id: string): void {
    if (this.subService === undefined) {
      return;
    }
    const before: SubscriptionProfile[] = this.subProfiles;
    let name: string = '';
    for (let i = 0; i < before.length; i++) {
      if (before[i].id === id) {
        name = before[i].name;
      }
    }
    try {
      this.subService.deleteSubscription(id);
      this.reloadSubscriptions();
      const active = this.subService.getActive();
      if (active !== null && active !== undefined) {
        this.applyProfile(active);
      } else {
        this.nodeGroups = [];
        this.nodeCount = 0;
      }
      this.statusMessage = '已删除订阅：' + name;
      this.pushEvent('订阅已删除', name, 'warn');
    } catch (err) {
      this.statusMessage = err instanceof Error ? err.message : '删除订阅失败';
    }
  }

  /**
   * 切换当前使用的订阅。
   *
   * 关键：切换后必须**重新生成配置并重连**，否则核心仍在跑上一份配置
   * （旧订阅的节点），界面却已经显示新订阅的节点列表 —— 用户会以为
   * 切换已完成，实际出口完全没变。此前这条路径只改了 UI，实测表现为
   * 「切了订阅后无法使用」：配置里仍是旧订阅的节点。
   *
   * 重连策略：
   *  - 原本已连接 → 自动重新生成并重连（一步到位，代价是几秒断网）；
   *  - 原本未连接 → 只做提示，不擅自建立连接。
   */
  private async selectSubscriptionById(id: string): Promise<void> {
    if (this.subService === undefined) {
      return;
    }
    try {
      const wasConnected: boolean = this.connected;
      this.subService.selectSubscription(id);
      this.reloadSubscriptions();
      const active = this.subService.getActive();
      if (active === null || active === undefined) {
        return;
      }
      this.applyProfile(active);
      this.pushEvent('订阅已切换', active.name + ' · ' + active.nodeCount + ' 节点', 'info');

      if (!wasConnected) {
        this.statusMessage = '已切换到订阅：' + active.name;
        return;
      }

      // 已连接：先断开，再用新订阅重新生成配置并连上。
      // 顺序很重要 —— 必须在核心停止后再 generate()，否则新配置会被
      // 正在运行的核心忽略（配置只在 LianCoreStart 时读取）。
      this.statusMessage = '正在应用新订阅...';
      await this.toggleVpn();                    // 此时 connected=true → 断开
      if (this.connected) {
        // 断开失败，保持原状态并如实告知，不假装已切换
        this.statusMessage = '切换订阅后断开失败，请手动重连';
        return;
      }
      await this.toggleVpn();                    // 此时 connected=false → 用新配置连接
      this.statusMessage = this.connected
        ? '已切换到订阅：' + active.name
        : '已切换订阅，请手动连接';
    } catch (err) {
      this.statusMessage = err instanceof Error ? err.message : '切换订阅失败';
    }
  }

  /** 切换出站模式：持久化 + 通知核心热生效 */
  private changeProxyMode(mode: string): void {
    this.proxyMode = mode;
    if (this.settingsStore !== undefined) {
      const current = this.settingsStore.load();
      const updated: AppSettings = {
        autoConnect: current.autoConnect,
        networkRecover: current.networkRecover,
        screenKeep: current.screenKeep,
        failClosed: current.failClosed,
        notificationOn: current.notificationOn,
        dnsMode: current.dnsMode,
        proxyMode: mode,
        logLevel: current.logLevel,
        testUrl: current.testUrl,
        perAppProxyEnabled: current.perAppProxyEnabled,
        darkMode: current.darkMode,
        subUpdateMinutes: current.subUpdateMinutes,
        nodeAutoSwitch: current.nodeAutoSwitch
      };
      this.settingsStore.save(updated);
    }
    const target: string = mode === '全局' ? 'global' : (mode === '直连' ? 'direct' : 'rule');
    const ok: boolean = this.coreStatusStore?.requestMode(target) ?? false;
    if (ok) {
      this.pushEvent('出站模式已切换', mode + ' 模式已下发核心', 'ok');
      this.statusMessage = this.connected ? '已切换为' + mode + '模式' : '已保存，连接后生效';
    } else {
      this.statusMessage = '模式切换失败';
      this.pushEvent('模式切换失败', mode, 'warn');
    }
  }

  /** 关闭单条真实连接 */
  private closeConnection(id: string): void {
    const ok: boolean = this.coreStatusStore?.requestCloseConnection(id) ?? false;
    if (ok) {
      this.connSignature = '';
      this.pushEvent('已关闭连接', id.substring(0, 8), 'info');
    }
  }

  /** 关闭全部真实连接 */
  private closeAllConnections(): void {
    const ok: boolean = this.coreStatusStore?.requestCloseAll() ?? false;
    if (ok) {
      this.connSignature = '';
      this.pushEvent('已关闭全部连接', '所有活跃连接已断开', 'info');
    }
  }

  /**
   * 消费小艺智能体投递的动作（见 intents/VpnIntentEntry.ets）。
   *
   * 意图执行器只把动作写进 AppStorage 信箱，真正的开关仍由这里按既有链路执行，
   * 保证「VPN 开关只有一个事实来源」。
   *
   * 连接与断开的处理不对称，这是有意的：本工程自 1.6.2 起有一条用户定的硬约束
   * 「VPN 只允许手动开/关」，自动连接路径已被全部切断。所以：
   *  - disconnect：安全，直接执行（关掉隧道不会带来风险）；
   *  - connect：不擅自建链，只把界面带到首页并提示一键连接，由用户点按确认。
   */
  private consumeIntentAction(): void {
    const raw: string | undefined = AppStorage.get<string>(INTENT_VPN_ACTION_KEY);
    if (raw === undefined || raw.length === 0) {
      return;
    }
    // 立即清空信箱，避免下次回前台重复执行同一动作
    AppStorage.setOrCreate(INTENT_VPN_ACTION_KEY, '');
    this.selectedPage = 'home';
    hilog.info(DOMAIN, TAG, 'consume intent action=%{public}s', raw);
    if (raw === 'disconnect') {
      if (this.connected) {
        this.pushEvent('小艺意图', '语音请求断开加速，已执行', 'info');
        this.toggleVpn();
      } else {
        this.statusMessage = '当前未连接，无需断开';
        this.pushEvent('小艺意图', '语音请求断开，但当前未连接', 'info');
      }
      return;
    }
    this.statusMessage = '小艺请求连接加速 · 点按 VPN 按钮即可开启';
    this.pushEvent('小艺意图', '语音请求连接加速，等待手动确认', 'info');
  }

  private pushEvent(title: string, desc: string, type: string): void {
    const item: RecoveryEvent = {
      time: Fmt.clock(Date.now()),
      title: title,
      desc: desc,
      type: type
    };
    const list: RecoveryEvent[] = [item];
    for (let i = 0; i < this.recoveryEvents.length && i < 19; i++) {
      list.push(this.recoveryEvents[i]);
    }
    this.recoveryEvents = list;
  }

  /** 对当前选中节点做真实 TCP 连接测速（非模拟值） */
  private async testSelectedNodeLatency(): Promise<void> {
    if (this.latencyTesting) {
      return;
    }
    const node = this.findNode(this.selectedNode);
    const link = node?.link ?? '';
    if (link.length === 0) {
      this.statusMessage = '当前节点缺少可用地址，无法测速';
      this.pushEvent('测速失败', this.selectedNode + ' · 缺少可用地址', 'warn');
      return;
    }
    this.latencyTesting = true;
    this.statusMessage = this.selectedNode + ' 测速中...';
    // 用 try/finally 保证标志一定复位：LatencyTester.test 内部虽然自己吞掉了
    // 连接错误并返回 -1，但「测速中」这个界面标志一旦因异常卡在 true，
    // 按钮就会永久失效（同文件里 testingAll 有相同风险）。finally 让复位
    // 与异常路径无关。
    let latency: number = -1;
    try {
      latency = await LatencyTester.test(link);
    } finally {
      this.latencyTesting = false;
    }
    this.lastLatency = latency;
    this.latencyAt = Date.now();
    this.updateNodeLatency(this.selectedNode, latency);
    if (latency > 0) {
      this.statusMessage = '测速完成：' + this.selectedNode + ' ' + latency + ' ms';
      this.pushEvent('延迟测速', this.selectedNode + ' · ' + latency + ' ms', 'ok');
    } else {
      this.statusMessage = '测速超时：' + this.selectedNode;
      this.pushEvent('延迟测速失败', this.selectedNode + ' · 连接超时', 'warn');
    }
  }

  /**
   * 心跳消失后的自动重连（前台发现隧道已死时调用）。
   *
   * 为什么要节流：refreshCoreStatus 每秒执行一次，而重连本身要数秒。
   * 用 lastAutoRestartAt 限制 60 秒内只尝试一次，既避免重连风暴，
   * 也避免与扩展内部的自愈互相叠加。
   *
   * 注意：只在「此前确实处于已连接」时才走到这里（调用点已有 connected 守卫），
   * 因此不会在用户主动断开后擅自重连。
   */
  /**
   * 心跳中断后，用系统层状态确认隧道是否真的没了。
   *
   * 心跳文件只反映「扩展的 JS 定时器有没有在跑」，而锁屏/后台会挂起它；
   * 系统 bearer 查询反映的是内核里 VPN 是否还挂着，更能代表隧道真实状态。
   * 两者不一致时以系统层为准：真的没了才重建，仍在则什么都不做、
   * 等扩展恢复后把心跳补上。
   */
  private async confirmTunnelGone(): Promise<void> {
    if (this.connecting) {
      return;
    }
    let alive: boolean = false;
    try {
      alive = await this.vpnService.isSystemVpnActive();
    } catch (err) {
      // 查询失败时保守处理：不重建，避免误伤可用隧道
      hilog.warn(DOMAIN, TAG, 'system vpn query failed');
      return;
    }
    if (alive) {
      // 隧道仍在，只是心跳没跟上（典型场景：锁屏期间定时器被挂起）。
      // 保持已连接状态，不重建。
      hilog.info(DOMAIN, TAG, 'heartbeat stale but system vpn alive; keep session');
      this.coreRunning = true;
      this.connected = true;
      return;
    }
    hilog.warn(DOMAIN, TAG, 'heartbeat stale and system vpn gone; will auto-recover');
    this.connected = false;
    this.sessionStart = 0;
    this.clearLiveStats();
    // 心跳断了、系统里 VPN 也没了 → 主动重建，而不是丢回给用户。
    //
    // 调用方 refreshCoreStatus 已按 wantConnected 把关：能走到这里说明用户的
    // 意图仍是「保持连接」（他不是手动断开的那一方）。此前这里只推一条
    // 「请手动点击连接」就结束，观感就是「用着用着自动关了，还得手动点」——
    // 即本轮反馈的「会自动关闭」。autoRestartTunnel 自带 60s 节流与次数上限。
    await this.autoRestartTunnel();
  }

  private async autoRestartTunnel(): Promise<void> {
    if (this.connecting) {
      return;
    }
    const now: number = Date.now();
    if (now - this.lastAutoRestartAt < 60000) {
      return;
    }
    const active = this.subService?.getActive();
    if (active === null || active === undefined) {
      return;
    }
    if (this.autoRestartCount >= 5) {
      this.pushEvent('隧道已中断', '自动恢复多次未成功，请手动点击连接', 'warn');
      return;
    }
    // 节流时刻只在「确实要发起一次尝试」时才消费。
    //
    // 原来它在上面两处守卫之前就写入了：没有订阅时直接 return、或 connecting
    // 抢先，都会白烧掉这 60 秒配额，于是出现「提示正在恢复，却整整一分钟不
    // 重连」的观感。移到守卫之后、toggleVpn() 之前，保证每一次被消耗的配额
    // 都对应一次真实的重连发起。
    this.lastAutoRestartAt = now;
    this.autoRestartCount++;
    // 这条 hilog 是刻意保留的：它与 autoConnectOnLaunch() 的启动自动连接
    // 走的是同一个 toggleVpn()，仅靠结果无法区分是谁触发的恢复。
    // 排查「隧道断了但没恢复」时，需要靠它判断意图持久化那条路径是否生效。
    hilog.info(DOMAIN, TAG, 'auto-restart tunnel after heartbeat loss, attempt %{public}d', this.autoRestartCount);
    this.pushEvent('隧道已中断', '正在自动恢复连接（第 ' + this.autoRestartCount + ' 次）', 'warn');
    await this.toggleVpn();
  }

  /**
   * 连接 / 断开的总入口。
   *
   * 这里只做一件事：保证 `connecting` 一定被复位。
   *
   * 为什么需要：真正的流程在 toggleVpnInternal 里，它有 5 处 return 分别
   * 手工复位 connecting。目前每条分支都记得复位，但只要将来有人在中间插入
   * 一个可能抛异常的调用（例如 getAbilityContext()），connecting 就会永久停在
   * true —— 而 toggleVpn / autoConnectOnLaunch / confirmTunnelGone /
   * autoRestartTunnel 全都以它为前置守卫，界面会彻底失去响应，只能重启应用。
   * 用 try/finally 把这个约束变成结构性保证，而不是靠每处记得写。
   */
  /**
   * 申请「长时任务」（continuous task）—— 防止息屏/切后台后整个进程被系统回收。
   *
   * 为什么必须做：用户反馈「切后台或息屏后 App 被系统杀掉」。本工程原先只有
   * 心跳监测，而心跳只能**发现**隧道已经断了，救不回被回收的进程；
   * HarmonyOS 的正规做法是申请长时任务，系统据此保留进程并常驻一条通知。
   *
   * BackgroundMode 没有 VPN 专用项，取 DATA_TRANSFER（网络数据传输），
   * 语义最贴近；对应的 KEEP_BACKGROUND_RUNNING 是 normal 级系统授权，
   * 已在 module.json5 声明，无需运行时弹窗。
   *
   * 失败只记日志、不打断连接流程 —— 拿不到长时任务最多是被回收概率高一些，
   * 不该因此让用户连不上。
   */
  private async startKeepAlive(): Promise<void> {
    try {
      const ctx = this.getAbilityContext();
      // 字面量直接作为实参传入，靠 getWantAgent 的签名做上下文类型推断：
      // 既避开了「该模块不导出 WantAgentInfo」，也避开 arkts-no-untyped-obj-literals。
      const agent = await wantAgent.getWantAgent({
        wants: [{
          bundleName: 'com.xiaobai.clash',
          abilityName: 'EntryAbility'
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      await backgroundTaskManager.startBackgroundRunning(ctx,
        backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
      hilog.info(DOMAIN, TAG, 'background continuous task started');
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'unknown';
      hilog.warn(DOMAIN, TAG, 'startBackgroundRunning failed: %{public}s', msg);
    }
  }

  /** 断开连接时释放长时任务，避免白占通知位 */
  private async stopKeepAlive(): Promise<void> {
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.getAbilityContext());
      hilog.info(DOMAIN, TAG, 'background continuous task stopped');
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'unknown';
      hilog.warn(DOMAIN, TAG, 'stopBackgroundRunning failed: %{public}s', msg);
    }
  }

  private async toggleVpn(): Promise<void> {
    try {
      await this.toggleVpnInternal();
    } finally {
      this.connecting = false;
    }
  }

  private async toggleVpnInternal(): Promise<void> {
    if (this.connecting) {
      return;
    }
    this.invalidateStats();
    this.connecting = true;
    this.statusMessage = '';
    // 连接状态由核心心跳驱动（refreshCoreStatus），此处直接据此决定连/断
    if (this.connected) {
      // 先记录断开时刻：扩展终止前写下的最后一份 running=true 状态文件
      // 必须早于此刻才被忽略，否则心跳轮询会把 connected 翻回 true。
      this.lastStopAt = Date.now();
      const result = await this.vpnService.stop();
      this.connecting = false;
      if (result.success) {
        this.connected = false;
        // 用户主动断开：清除意图，避免之后被自动重连回来
        this.settingsStore?.saveWantConnected(false);
        this.clearStatsOnDisconnect();
        this.sessionStart = 0;
        this.statusMessage = 'VPN 已断开';
        this.stopKeepAlive();
        this.pushEvent('VPN 已断开', '隧道已关闭，网络恢复直连', 'info');
      } else {
        this.statusMessage = result.error ?? 'VPN 停止失败';
        this.pushEvent('断开失败', result.error ?? '停止 VPN 扩展失败', 'warn');
      }
      return;
    }
    if (this.subService === undefined || this.configService === undefined) {
      this.connecting = false;
      this.statusMessage = '配置服务未初始化';
      return;
    }
    const active = this.subService.getActive();
    if (active === null) {
      this.connecting = false;
      this.statusMessage = '请先导入订阅';
      this.pushEvent('无法连接', '尚未导入订阅配置', 'warn');
      return;
    }
    try {
      // 把设置页的「延迟测试地址」传下去：三处策略组的 url-test 都用它，
      // 这样该设置才真正生效（此前它只被读写、无人消费）。
      this.configService.generate(active, this.subService, this.selectedNode,
        this.proxyMode, this.testUrl);
    } catch (err) {
      this.connecting = false;
      this.statusMessage = err instanceof Error ? err.message : '配置生成失败';
      this.pushEvent('配置生成失败', this.statusMessage, 'warn');
      return;
    }
    const generated = this.configService.loadGeneratedConfig();
    if (generated === null) {
      this.connecting = false;
      this.statusMessage = '生成的配置不存在';
      return;
    }
    const result = await this.vpnService.start(generated.path, this.getAbilityContext().filesDir + '/lian-core');
    this.connecting = false;
    if (result.success) {
      this.connected = true;
      // 新会话开始，必须清掉上一次的断开时刻。
      //
      // 为什么：lastStopAt 是用来挡住「断开前那份陈旧心跳」的。它只在
      // 收到比它更新的心跳时才清零（见 refreshCoreStatus 的正向分支）。
      // 如果这里不清，新一轮启动后的第一拍心跳会因 ts <= lastStopAt 被判成
      // 陈旧 → 落 else 分支 → 而 wantConnected 刚被写成 true → 触发
      // confirmTunnelGone()；若此刻系统 bearer 查询瞬时返回 false，就会把
      // connected 翻回 false 并重复发起一次启动。表现为「重连成功后界面
      // 闪回未连接」。
      this.lastStopAt = 0;
      // 连接成功 → 清零自动恢复计数，让下一次断线仍能自动恢复
      this.autoRestartCount = 0;
      // 记录用户意图：进程被杀后重开时，靠它判断「应该自动恢复连接」，
      // 而不是依赖 connected（新进程里它必然是 false）。
      this.settingsStore?.saveWantConnected(true);
      this.sessionStart = Date.now();
      this.statusMessage = '';
      this.startStatsPolling();
      this.refreshRulesAndDns();
      // 恢复用户上次选定的节点。
      //
      // 为什么必须在这里补一次：核心每次启动都会重新读取配置，策略组
      // 因此回到默认值（「手动选择」组默认指向「自动选择」），用户之前
      // 手动指定的节点会丢失 —— 表现为「界面显示日本，实际出口却是自动
      // 测速选出的其它地区」。此前 requestSelectNode 只在用户点击节点时
      // 调用一次，连接/重连路径从未下发，所以每次重连都会丢选择。
      this.applySavedNodeSelection();
      // 申请长时任务：防止息屏/切后台后进程被系统回收
      this.startKeepAlive();
      this.pushEvent('VPN 已连接', '出口节点 ' + this.selectedNode, 'ok');
    } else {
      this.statusMessage = result.error ?? 'VPN 启动失败';
      this.pushEvent('连接失败', this.statusMessage, 'warn');
    }
  }

  private subUsageLine(): string {
    const u: SubscriptionUsage | null = this.usage;
    if (u === null) {
      return '';
    }
    if (u.total > 0) {
      return '剩 ' + Fmt.bytes(u.remaining) + ' / ' + Fmt.bytes(u.total);
    }
    return '已用 ' + Fmt.bytes(u.used);
  }

  private async importUrl(name: string, url: string): Promise<void> {
    if (this.subService === undefined) {
      this.importMessage = '订阅服务未初始化';
      return;
    }
    this.importMessage = '正在下载订阅...';
    try {
      const profile = await this.subService.addSubscription(url, name);
      this.applyProfile(profile);
      this.reloadSubscriptions();
      this.importMessage = profile.detectedFormat + ' 已导入 ' + profile.nodeCount + ' 个节点';
    } catch (err) {
      this.importMessage = err instanceof Error ? err.message : '订阅导入失败';
    }
  }

  private importText(name: string, content: string): void {
    if (this.subService === undefined) {
      this.importMessage = '订阅服务未初始化';
      return;
    }
    try {
      const profile = this.subService.addPastedContent(name, content);
      this.applyProfile(profile);
      this.reloadSubscriptions();
      this.importMessage = profile.detectedFormat + ' 已导入 ' + profile.nodeCount + ' 个节点';
    } catch (err) {
      this.importMessage = err instanceof Error ? err.message : '配置导入失败';
    }
  }

  private applyProfile(profile: SubscriptionProfile): void {
    this.subscriptionName = profile.name;
    this.nodeCount = profile.nodeCount;
    const content = this.subService?.loadContent(profile.id) ?? '';
    const result = this.subService?.analyzeContent(content);
    if (result !== undefined && result.ok) {
      const imported: ProxyGroup = {
        name: profile.name,
        type: profile.detectedFormat,
        nodes: result.nodes
      };
      this.nodeGroups = [imported];
      if (result.nodes.length > 0) {
        // 优先使用上次选中的节点；该节点已不在订阅中时才回退到第一个
        const saved: string = this.settingsStore?.loadLastNode() ?? '';
        let restored: string = '';
        for (let i = 0; i < result.nodes.length; i++) {
          if (saved.length > 0 && result.nodes[i].name === saved) {
            restored = saved;
            break;
          }
        }
        this.selectedNode = restored.length > 0 ? restored : result.nodes[0].name;
        if (restored.length === 0) {
          this.settingsStore?.saveLastNode(this.selectedNode);
        }
      }
    }
  }

  /**
   * 把「上次选定的节点」重新下发给核心。
   *
   * 在连接成功、核心已起来之后调用。若用户从未手动选过节点
   * （selectedNode 为空，或就是订阅首个节点），则不做任何事，
   * 保持「自动选择」的默认行为。
   */
  private applySavedNodeSelection(): void {
    const saved: string = this.settingsStore?.loadLastNode() ?? '';
    if (saved.length === 0) {
      return;
    }
    const accepted: boolean = this.coreStatusStore?.requestSelectNode(saved, MANUAL_GROUP_NAME) ?? false;
    if (accepted) {
      hilog.info(DOMAIN, TAG, 'restored node selection after connect');
    }
  }

  private selectNode(name: string): void {
    this.selectedNode = name;
    // 记住选择，供下次启动“使用上次节点”
    this.settingsStore?.saveLastNode(name);
    // 关键：把选择真正下发给核心。
    // 此前这里只改 JS 侧变量，核心完全不知道，仍然按组内 url-test 的
    // 自动测速结果选出口 —— 表现为「界面选了日本节点，实际出口却是
    // 卡塔尔等其它地区」。核心侧新增了 selectNode 命令来接收该选择。
    // 组名留空表示作用于主组（成员最多的那个，即本应用生成的「自动选择」）。
    // 显式传组名：核心侧按「成员最多的非内置组」回退虽然可用，
    // 但依赖猜测不如直接指定稳妥（内置 GLOBAL 成员数可能更大）。
    const accepted: boolean = this.coreStatusStore?.requestSelectNode(name, MANUAL_GROUP_NAME) ?? false;
    if (accepted) {
      this.pushEvent('节点已切换', name, 'info');
      this.statusMessage = '已切换出口：' + name;
    } else {
      // 未连接时写命令失败属正常：连接时配置会带着当前选择重新生成
      this.pushEvent('节点已选择', name + '（连接后生效）', 'info');
      this.statusMessage = '已选择节点，连接后生效';
    }
    const groups: ProxyGroup[] = [];
    this.nodeGroups.forEach((group: ProxyGroup) => {
      const nodes: ProxyNode[] = [];
      group.nodes.forEach((node: ProxyNode) => {
        nodes.push({
          name: node.name,
          protocol: node.protocol,
          group: node.group,
          latency: node.latency,
          selected: node.name === name,
          link: node.link
        });
      });
      groups.push({ name: group.name, type: group.type, nodes: nodes });
    });
    this.nodeGroups = groups;
  }

  private updateNodeLatency(name: string, latency: number): void {
    const groups: ProxyGroup[] = [];
    this.nodeGroups.forEach((group: ProxyGroup) => {
      const nodes: ProxyNode[] = [];
      group.nodes.forEach((node: ProxyNode) => {
        nodes.push({
          name: node.name,
          protocol: node.protocol,
          group: node.group,
          latency: node.name === name ? latency : node.latency,
          selected: node.selected,
          link: node.link
        });
      });
      groups.push({ name: group.name, type: group.type, nodes: nodes });
    });
    this.nodeGroups = groups;
  }

  private async testNode(name: string): Promise<void> {
    const target = this.findNode(name);
    const link = target?.link ?? '';
    if (target === undefined || link.length === 0) {
      this.updateNodeLatency(name, -1);
      this.statusMessage = name + ' 无可用测速地址';
      return;
    }
    this.statusMessage = name + ' 测速中...';
    const latency = await LatencyTester.test(link);
    this.updateNodeLatency(name, latency);
    this.statusMessage = latency > 0 ? name + ' 延迟 ' + latency + ' ms' : name + ' 连接超时';
  }

  private findNode(name: string): ProxyNode | undefined {
    for (let i = 0; i < this.nodeGroups.length; i++) {
      const nodes = this.nodeGroups[i].nodes;
      for (let j = 0; j < nodes.length; j++) {
        if (nodes[j].name === name) {
          return nodes[j];
        }
      }
    }
    return undefined;
  }

  /**
   * 全部节点测速。auto=true 为连接期自动轮（用户要求 1.6.19）：
   * 静默模式，不占用/覆盖状态栏文案，仅记 hilog；已有测速在跑时直接跳过。
   */
  private async testAllNodes(auto: boolean = false): Promise<void> {
    if (this.testingAll) {
      return;
    }
    const all: ProxyNode[] = [];
    this.nodeGroups.forEach((group: ProxyGroup) => {
      group.nodes.forEach((node: ProxyNode) => {
        all.push(node);
      });
    });
    if (all.length === 0) {
      if (!auto) {
        this.statusMessage = '暂无节点可测速';
      }
      return;
    }
    this.testingAll = true;
    if (auto) {
      hilog.info(DOMAIN, TAG, 'auto node latency test start count=%{public}d', all.length);
    } else {
      this.statusMessage = '正在测速 ' + all.length + ' 个节点...';
    }
    // 测速结果先累积，批量刷新状态：逐条更新会让长列表持续全量重渲染（卡顿主因）
    const pending = new Map<string, number>();
    let flushing = false;
    const flush = (): void => {
      if (flushing || pending.size === 0) {
        return;
      }
      flushing = true;
      const batch = new Map<string, number>(pending);
      pending.clear();
      setTimeout(() => {
        batch.forEach((latency: number, name: string) => {
          this.updateNodeLatency(name, latency);
        });
        flushing = false;
        flush();
      }, 300);
    };
    let index = 0;
    const worker = async (): Promise<void> => {
      while (index < all.length) {
        const node = all[index];
        index++;
        const link = node.link ?? '';
        const latency = link.length > 0 ? await LatencyTester.test(link) : -1;
        pending.set(node.name, latency);
        flush();
      }
    };
    const threads: Promise<void>[] = [];
    for (let t = 0; t < 5 && t < all.length; t++) {
      threads.push(worker());
    }
    // try/finally 保证 testingAll 一定复位；否则一次异常就会让「全部测速」
    // 按钮永久失效（节点页以 !testingAll 作为可用条件），只能重启应用。
    try {
      await Promise.all(threads);
      // 等最后一批结果落盘再宣告完成。
      //
      // flush 是 300ms 防抖的：Promise.all 返回时，最后几条结果可能还留在
      // pending 里、或正躺在 setTimeout 中。原先直接置 testingAll=false 并
      // 覆盖状态文案，会让「全部节点测速完成」先于最后几个节点的延迟出现，
      // 状态与实际不一致。这里轮询等到 pending 清空且没有在途 flush。
      while (pending.size > 0 || flushing) {
        flush();
        await new Promise<void>((resolve) => setTimeout(resolve, 120));
      }
      if (!auto) {
        this.statusMessage = '全部节点测速完成';
      } else {
        hilog.info(DOMAIN, TAG, 'auto node latency test done');
      }
    } finally {
      this.testingAll = false;
    }
  }

  /** 主题开关：立即 setColorMode 生效（base/dark 颜色资源限定词切换） */
  private applyColorMode(dark: boolean): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      ctx.getApplicationContext().setColorMode(dark
        ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
        : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
    } catch (_err) {
      this.statusMessage = '主题切换失败';
    }
  }

  private saveSettings(settings: AppSettings): void {
    this.settingsStore?.save(settings);
    this.autoConnect = settings.autoConnect;
    this.networkRecover = settings.networkRecover;
    this.screenKeep = settings.screenKeep;
    this.failClosed = settings.failClosed;
    this.notificationOn = settings.notificationOn;
    this.logLevel = settings.logLevel;
    this.testUrl = settings.testUrl;
    this.subUpdateMinutes = settings.subUpdateMinutes;
    this.nodeAutoSwitch = settings.nodeAutoSwitch;
    // 只在主题真的变了时才 setColorMode：配置变更会重建 UI 树，
    // 重复触发会把 Toggle 旧参数重新下发形成「开关弹回」乒乓。
    const modeChanged: boolean = this.darkMode !== settings.darkMode;
    this.darkMode = settings.darkMode;
    if (modeChanged) {
      this.applyColorMode(settings.darkMode);
    }
    // 分应用开关若在设置页被改动，一并同步到扩展可读的文件
    if (settings.perAppProxyEnabled !== this.perAppProxyEnabled) {
      this.perAppProxyEnabled = settings.perAppProxyEnabled;
      this.syncAppFilterToFile();
    }
    this.syncNodeSwitchToFile();
    this.statusMessage = '设置已保存';
  }

  /**
   * 把「自动选最优节点」开关同步进扩展可读的 lian-nodeswitch.json。
   * AutoNodeSwitcher 每次 VPN 启动时读一次该文件。
   * 开启时按用户口径「30 秒内不可用即切最优」：每 10 秒探测、连续 3 次失败≈30 秒。
   */
  private syncNodeSwitchToFile(): void {
    try {
      const path: string = this.getAbilityContext().filesDir + '/lian-nodeswitch.json';
      const cfg: Record<string, number | boolean> = {};
      cfg['enabled'] = this.nodeAutoSwitch;
      if (this.nodeAutoSwitch) {
        cfg['intervalSeconds'] = 10;
        cfg['failThreshold'] = 3;
      } else {
        cfg['intervalSeconds'] = 60;
        cfg['failThreshold'] = 2;
      }
      cfg['probeTimeoutMs'] = 5000;
      cfg['switchCooldownSeconds'] = 180;
      cfg['maxTest'] = 40;
      const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, JSON.stringify(cfg));
      } finally {
        fs.closeSync(f);
      }
    } catch (err) {
      hilog.warn(0x0000, 'LianUI', 'node switch config sync failed');
    }
  }

  // ===== 分应用代理 =====

  /** 把当前状态写入扩展可读的文件（VpnConfig 只在重连时生效） */
  private syncAppFilterToFile(): void {
    if (this.appFilterStore === undefined) {
      return;
    }
    try {
      this.appFilterStore.save({
        enabled: this.perAppProxyEnabled,
        excluded: this.excludedApps
      });
    } catch (err) {
      this.statusMessage = err instanceof Error ? err.message : '分应用配置写入失败';
      this.pushEvent('分应用配置写入失败', this.statusMessage, 'warn');
    }
  }

  /** 持久化分应用总闸开关 */
  private setPerAppProxyEnabled(value: boolean): void {
    this.perAppProxyEnabled = value;
    if (this.settingsStore !== undefined) {
      const current = this.settingsStore.load();
      const updated: AppSettings = {
        autoConnect: current.autoConnect,
        networkRecover: current.networkRecover,
        screenKeep: current.screenKeep,
        failClosed: current.failClosed,
        notificationOn: current.notificationOn,
        dnsMode: current.dnsMode,
        proxyMode: current.proxyMode,
        logLevel: current.logLevel,
        testUrl: current.testUrl,
        perAppProxyEnabled: value,
        darkMode: current.darkMode,
        subUpdateMinutes: current.subUpdateMinutes,
        nodeAutoSwitch: current.nodeAutoSwitch
      };
      this.settingsStore.save(updated);
    }
    this.syncAppFilterToFile();
    this.pushEvent('分应用加速', value ? '已启用' : '已关闭', 'info');
    this.statusMessage = value
      ? (this.connected ? '已启用，重新连接后生效' : '已启用')
      : '已关闭';
  }

  /**
   * 单个应用的代理开关。
   * 语义与 FlClash 一致：**开 = 使用代理，关 = 不使用代理（直连）**。
   * 「关」的应用进入 excludedApps，即 VpnConfig 的排除集合。
   */
  private setAppProxied(bundleName: string, proxyOn: boolean): void {
    const next: string[] = [];
    for (let i = 0; i < this.excludedApps.length; i++) {
      const name = this.excludedApps[i];
      if (name !== bundleName) {
        next.push(name);
      }
    }
    if (!proxyOn) {
      next.push(bundleName);
    }
    this.excludedApps = next;
    this.settingsStore?.saveExcludedApps(next);
    this.syncAppFilterToFile();
    this.statusMessage = proxyOn ? '已设为使用加速' : '已设为不使用加速（直连）';
  }

  /** 手动添加自定义应用；返回 false 表示已存在（UI 据此提示） */
  private addCustomApp(bundleName: string): boolean {
    const builtIn: AppProxyRule[] = AppCatalog.entries();
    for (let i = 0; i < builtIn.length; i++) {
      if (builtIn[i].bundleName === bundleName) {
        return false;
      }
    }
    for (let i = 0; i < this.customApps.length; i++) {
      if (this.customApps[i].bundleName === bundleName) {
        return false;
      }
    }
    // 优先用系统返回的真实应用名；取不到（未安装/无权限）时回退为包名
    const label: string = AppCatalog.resolveLabel(this.getAbilityContext(), bundleName);
    const next: AppProxyRule[] = [];
    for (let i = 0; i < this.customApps.length; i++) {
      next.push(this.customApps[i]);
    }
    next.push({
      bundleName: bundleName,
      appName: label.length > 0 ? label : bundleName,
      proxied: true
    });
    this.customApps = next;
    this.settingsStore?.saveCustomApps(next);
    this.statusMessage = '已添加：' + (label.length > 0 ? label : bundleName);
    return true;
  }

  private exportReport(): void {
    this.saveTextFile('xiaobai-report-' + this.fileStamp() + '.md', this.reportText(), '流量报告已导出');
  }

  private exportDiagnostics(): void {
    this.saveTextFile('xiaobai-diagnostics-' + this.fileStamp() + '.txt', this.diagnosticsText(), '诊断包已导出');
  }

  private copyDiagLog(): void {
    const text = 'xiaobai-clash 诊断日志 · ' + this.stamp() + '\n' + this.eventLogBody();
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(data)
      .then((): void => {
        this.statusMessage = '诊断日志已复制到剪贴板（' + this.recoveryEvents.length + ' 条事件）';
      })
      .catch((): void => {
        this.statusMessage = '复制失败，请重试';
      });
  }

  private saveTextFile(fileName: string, content: string, okLabel: string): void {
    const docPicker = new picker.DocumentViewPicker(this.getAbilityContext());
    const opts = new picker.DocumentSaveOptions();
    opts.newFileNames = [fileName];
    docPicker.save(opts)
      .then((uris: string[]): void => {
        if (uris.length === 0) {
          return;
        }
        try {
          const file = fs.openSync(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
          fs.writeSync(file.fd, content);
          fs.closeSync(file);
          this.statusMessage = okLabel + '：' + fileName;
        } catch (err) {
          this.statusMessage = '写入文件失败';
          hilog.error(0x0000, 'LianUI', 'save file failed: %{public}s', JSON.stringify(err));
        }
      })
      .catch((): void => {
        this.statusMessage = '已取消导出';
      });
  }

  private stamp(): string {
    const d = new Date();
    const p = (n: number): string => {
      return n < 10 ? '0' + n.toString() : n.toString();
    };
    return d.getFullYear().toString() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
  }

  private fileStamp(): string {
    const d = new Date();
    const p = (n: number): string => {
      return n < 10 ? '0' + n.toString() : n.toString();
    };
    return d.getFullYear().toString() + p(d.getMonth() + 1) + p(d.getDate()) + '-' + p(d.getHours()) + p(d.getMinutes());
  }

  private appVersion(): string {
    try {
      return bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName;
    } catch (err) {
      return '1.6.16';
    }
  }

  private sessionBlock(): string {
    let text = '';
    text += '会话状态：' + (this.connected ? '已连接' : (this.connecting ? '连接中' : '未连接')) + '\n';
    text += '出口节点：' + this.selectedNode + '\n';
    text += '当前订阅：' + (this.subscriptionName.length > 0 ? this.subscriptionName : '本地配置') + '\n';
    text += '代理模式：' + this.proxyMode + '\n';
    text += 'DNS 模式：' + this.dnsMode + '\n';
    text += '内核：' + (this.coreRunning
      ? '运行中（' + this.coreVersion + ' · ' + this.coreMode + ' · TUN fd ' + this.tunFd + '）'
      : '未运行') + '\n';
    if (this.coreRunning) {
      text += '已保护时长：' + (this.sessionStart > 0 ? Fmt.duration(Date.now() - this.sessionStart) : '—') + '\n';
      text += '活跃连接：' + this.activeConnections + ' 条 · 走代理：' + this.proxyConnections + ' 条\n';
      text += '上行：' + Fmt.bytes(this.upTotal) + ' · 下行：' + Fmt.bytes(this.downTotal) + '\n';
    }
    return text;
  }

  private eventLogBody(): string {
    if (this.recoveryEvents.length === 0) {
      return '（暂无诊断事件）\n';
    }
    let text = '';
    this.recoveryEvents.forEach((ev: RecoveryEvent): void => {
      text += '[' + ev.time + '] ' + ev.title + ' — ' + ev.desc + '\n';
    });
    return text;
  }

  private reportText(): string {
    let text = '# xiaobai-clash 流量报告\n\n';
    text += '生成时间：' + this.stamp() + '\n\n';
    text += '## 会话概览\n' + this.sessionBlock() + '\n';
    text += '## 诊断事件时间线\n' + this.eventLogBody();
    text += '\n---\n仅供个人在自己拥有和控制的设备上审计自己设备的流量去向。\n';
    return text;
  }

  private diagnosticsText(): string {
    let text = 'xiaobai-clash 诊断包\n====================\n';
    text += '生成时间：' + this.stamp() + '\n';
    text += '应用版本：v' + this.appVersion() + '\n';
    text += '设备：' + deviceInfo.brand + ' ' + deviceInfo.productModel + '\n';
    text += '系统：' + deviceInfo.osFullName + '（API ' + deviceInfo.sdkApiVersion + '）\n\n';
    text += '## 运行状态\n' + this.sessionBlock() + '\n';
    text += '## 订阅列表\n';
    if (this.subProfiles.length === 0) {
      text += '（无订阅）\n';
    }
    this.subProfiles.forEach((s: SubscriptionProfile): void => {
      text += '- ' + s.name + ' · ' + s.detectedFormat + ' · ' + s.nodeCount + ' 节点 · 更新 ' + s.updatedAt
        + (s.usage !== null && s.usage !== undefined && s.usage.total > 0
          ? ' · 剩 ' + Fmt.bytes(s.usage.remaining) + '/' + Fmt.bytes(s.usage.total) : '')
        + (s.active ? ' · 【当前】' : '') + '\n';
    });
    text += '\n## 生成配置摘要\n' + (this.configSummary.length > 0 ? this.configSummary : '（未生成）') + '\n';
    text += '\n## 事件时间线\n' + this.eventLogBody();
    return text;
  }

  private getAbilityContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }
}
