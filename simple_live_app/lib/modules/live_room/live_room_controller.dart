import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:share_plus/share_plus.dart';
import 'package:simple_live_app/app/app_style.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_app/app/event_bus.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/models/db/follow_user.dart';
import 'package:simple_live_app/models/db/history.dart';
import 'package:simple_live_app/modules/live_room/player/player_controller.dart';
import 'package:simple_live_app/modules/settings/danmu_settings_page.dart';
import 'package:simple_live_app/services/db_service.dart';
import 'package:simple_live_app/services/follow_service.dart';
import 'package:simple_live_app/widgets/desktop_refresh_button.dart';
import 'package:simple_live_app/widgets/follow_user_item.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class LiveRoomController extends PlayerController with WidgetsBindingObserver {
  final Site pSite;
  final String pRoomId;
  late LiveDanmaku liveDanmaku;
  LiveRoomController({
    required this.pSite,
    required this.pRoomId,
  }) {
    rxSite = pSite.obs;
    rxRoomId = pRoomId.obs;
    liveDanmaku = site.liveSite.getDanmaku();
    // 抖音应该默认是竖屏的
    if (site.id == "douyin") {
      isVertical.value = true;
    }
  }

  late Rx<Site> rxSite;
  Site get site => rxSite.value;
  late Rx<String> rxRoomId;
  String get roomId => rxRoomId.value;

  Rx<LiveRoomDetail?> detail = Rx<LiveRoomDetail?>(null);
  var online = 0.obs;
  var followed = false.obs;
  var liveStatus = false.obs;
  RxList<LiveSuperChatMessage> superChats = RxList<LiveSuperChatMessage>();

  /// 滚动控制
  final ScrollController scrollController = ScrollController();

  /// 聊天信息
  RxList<LiveMessage> messages = RxList<LiveMessage>();

  /// 清晰度数据
  RxList<LivePlayQuality> qualites = RxList<LivePlayQuality>();

  /// 当前清晰度
  var currentQuality = -1;
  var currentQualityInfo = "".obs;

  /// 线路数据
  RxList<String> playUrls = RxList<String>();
  int _playUrlRevision = 0;
  int _playUrlLookupToken = 0;
  _DouyuPlaybackRefresh? _douyuPlaybackRefresh;
  static const _douyuRefreshTimeout = Duration(seconds: 12);
  // A local cache lifetime, not an estimate of Douyu's actual token expiry.
  // Never reuse a prepared URL several minutes after a healthy backup recovers.
  static const _douyuPreparedUrlMaxAge = Duration(minutes: 1);

  Map<String, String>? playHeaders;

  /// 当前线路
  var currentLineIndex = -1;
  var currentLineInfo = "".obs;

  /// 退出倒计时
  var countdown = 60.obs;

  Timer? autoExitTimer;

  /// 设置的自动关闭时间（分钟）
  var autoExitMinutes = 60.obs;

  ///是否延迟自动关闭
  var delayAutoExit = false.obs;

  /// 是否启用自动关闭
  var autoExitEnable = false.obs;

  /// 是否禁用自动滚动聊天栏
  /// - 当用户向上滚动聊天栏时，不再自动滚动
  var disableAutoScroll = false.obs;

  /// 是否处于后台
  var isBackground = false;

  /// 进入后台的时间点，用于判断返回前台后是否需要重新拉流
  DateTime? _enterBackgroundTime;

  /// 返回前台后，后台停留超过该时长则强制重新拉取直播流
  /// 长时间挂后台后连接可能被系统挂起或落后于直播进度。
  static const Duration _backgroundReloadThreshold = Duration(seconds: 5);

  /// 返回前台后延迟重连弹幕，等待 Android 网络与 DNS 恢复
  Timer? _danmakuResumeTimer;

  /// 当前后台恢复操作代次；存在时忽略旧播放连接产生的结束和错误事件。
  int? _backgroundReloadGeneration;

  bool get _isReloadingAfterBackground =>
      _backgroundReloadGeneration == _streamOperationGeneration;

  /// 播放数据加载代次，用于丢弃旧异步请求的结果。
  int _streamOperationGeneration = 0;

  int? _streamLoadGeneration;
  int? _mediaRecoveryGeneration;
  static const int _maxPlaybackRetries = 3;
  bool _playbackRecoveryStopped = false;
  Timer? _playbackStableTimer;
  int? _playbackStableGeneration;
  bool _playbackStabilityInterrupted = false;
  bool _resumeStreamPending = false;
  int? _pendingPlaybackFailureGeneration;
  String? _pendingPlaybackError;
  Timer? _playbackErrorTimer;
  Completer<void>? _playbackErrorCheck;
  StreamSubscription<Playlist>? _playlistSubscription;

  @override
  void initStream() {
    super.initStream();
    _playlistSubscription = player.stream.playlist.listen((_) {
      syncPlayLine();
    });
  }

  void syncPlayLine({bool recoverNativeFailover = true}) {
    if (isClosed || isBackground || _isChangingStream) {
      return;
    }
    final playlist = player.state.playlist;
    if (playlist.index < 0 ||
        playlist.index >= playUrls.length ||
        !_matchesPlayUrls(playlist)) {
      return;
    }
    if (currentLineIndex != playlist.index) {
      currentLineIndex = playlist.index;
      currentLineInfo.value = "线路${currentLineIndex + 1}";
      _playbackStabilityInterrupted = true;
      if (_playbackRecoveryStopped ||
          mediaErrorRetryCount >= _maxPlaybackRetries) {
        return;
      }
      // mpv may advance to a backup without emitting completed. Prepare fresh
      // signed URLs without disturbing the connection it has just selected.
      final refresh = _douyuPlaybackRefresh;
      if (recoverNativeFailover &&
          refresh != null &&
          refresh.playUrl != null &&
          _isDouyuPlaybackRefreshCurrent(refresh)) {
        // A later native failover is another switch boundary. Use the ready
        // list here instead of letting mpv exhaust the remaining expired URLs.
        unawaited(_recoverPlayback(error: "斗鱼原生播放列表再次切线"));
      } else {
        _startDouyuPlaybackRefresh();
      }
    }
  }

  bool _matchesPlayUrls(Playlist playlist) {
    if (playlist.medias.length != playUrls.length) {
      return false;
    }
    for (var index = 0; index < playUrls.length; index += 1) {
      if (playlist.medias[index].uri != _playMedia(playUrls[index]).uri) {
        return false;
      }
    }
    return true;
  }

  Media _playMedia(String url) {
    if (AppSettingsController.instance.playerForceHttps.value) {
      url = url.replaceAll("http://", "https://");
    }
    return Media(url, httpHeaders: playHeaders);
  }

  void _cancelPlaybackErrorCheck() {
    _playbackErrorTimer?.cancel();
    _playbackErrorTimer = null;
    final check = _playbackErrorCheck;
    _playbackErrorCheck = null;
    if (check != null && !check.isCompleted) {
      check.complete();
    }
  }

  void _cancelPlaybackRecovery() {
    _cancelPlaybackErrorCheck();
    _cancelPlaybackStabilityCheck();
  }

  void _resetPlaybackRecovery() {
    _cancelDouyuPlaybackRefresh();
    _cancelPlaybackRecovery();
    _playbackRecoveryStopped = false;
    mediaErrorRetryCount = 0;
    _resumeStreamPending = false;
    _pendingPlaybackFailureGeneration = null;
    _pendingPlaybackError = null;
    errorMsg.value = "";
  }

  bool get _isChangingStream =>
      _streamLoadGeneration == _streamOperationGeneration ||
      _mediaRecoveryGeneration == _streamOperationGeneration ||
      _isReloadingAfterBackground;

  /// 直播间加载失败
  var loadError = false.obs;
  Object? error;
  StackTrace? _loadErrorStackTrace;

  // 开播时长状态变量
  var liveDuration = "00:00:00".obs;
  Timer? _liveDurationTimer;

  @override
  void onInit() {
    WidgetsBinding.instance.addObserver(this);
    if (FollowService.instance.followList.isEmpty) {
      FollowService.instance.loadData();
    }
    initAutoExit();
    showDanmakuState.value = AppSettingsController.instance.danmuEnable.value;
    followed.value = DBService.instance.getFollowExist("${site.id}_$roomId");
    loadData();

    scrollController.addListener(scrollListener);

    super.onInit();
  }

  void scrollListener() {
    if (scrollController.position.userScrollDirection ==
        ScrollDirection.forward) {
      disableAutoScroll.value = true;
    }
  }

  /// 初始化自动关闭倒计时
  void initAutoExit() {
    if (AppSettingsController.instance.autoExitEnable.value) {
      autoExitEnable.value = true;
      autoExitMinutes.value =
          AppSettingsController.instance.autoExitDuration.value;
      setAutoExit();
    } else {
      autoExitMinutes.value =
          AppSettingsController.instance.roomAutoExitDuration.value;
    }
  }

  void setAutoExit() {
    if (!autoExitEnable.value) {
      autoExitTimer?.cancel();
      return;
    }
    autoExitTimer?.cancel();
    countdown.value = autoExitMinutes.value * 60;
    autoExitTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      countdown.value -= 1;
      if (countdown.value <= 0) {
        timer = Timer(const Duration(seconds: 10), () async {
          await WakelockPlus.disable();
          exit(0);
        });
        autoExitTimer?.cancel();
        var delay = await Utils.showAlertDialog("定时关闭已到时,是否延迟关闭?",
            title: "延迟关闭", confirm: "延迟", cancel: "关闭", selectable: true);
        if (delay) {
          timer.cancel();
          delayAutoExit.value = true;
          showAutoExitSheet();
          setAutoExit();
        } else {
          delayAutoExit.value = false;
          await WakelockPlus.disable();
          exit(0);
        }
      }
    });
  }
  // 弹窗逻辑

  void refreshRoom() {
    //messages.clear();
    superChats.clear();
    liveDanmaku.stop();

    loadData();
  }

  /// 聊天栏始终滚动到底部
  void chatScrollToBottom() {
    if (scrollController.hasClients) {
      // 如果手动上拉过，就不自动滚动到底部
      if (disableAutoScroll.value) {
        return;
      }
      scrollController.jumpTo(scrollController.position.maxScrollExtent);
    }
  }

  /// 初始化弹幕接收事件
  void initDanmau() {
    liveDanmaku.onMessage = onWSMessage;
    liveDanmaku.onClose = onWSClose;
    liveDanmaku.onReady = onWSReady;
  }

  /// 接收到WebSocket信息
  void onWSMessage(LiveMessage msg) {
    if (msg.type == LiveMessageType.chat) {
      if (messages.length > 200 && !disableAutoScroll.value) {
        messages.removeAt(0);
      }

      // 关键词屏蔽检查
      for (var keyword in AppSettingsController.instance.shieldList) {
        Pattern? pattern;
        if (Utils.isRegexFormat(keyword)) {
          String removedSlash = Utils.removeRegexFormat(keyword);
          try {
            pattern = RegExp(removedSlash);
          } catch (e) {
            // should avoid this during add keyword
            Log.d("关键词：$keyword 正则格式错误");
          }
        } else {
          pattern = keyword;
        }
        if (pattern != null && msg.message.contains(pattern)) {
          Log.d("关键词：$keyword\n已屏蔽消息内容：${msg.message}");
          return;
        }
      }

      messages.add(msg);

      WidgetsBinding.instance.addPostFrameCallback(
        (_) => chatScrollToBottom(),
      );
      if (!liveStatus.value || isBackground) {
        return;
      }

      addDanmaku([
        DanmakuContentItem(
          msg.message,
          color: Color.fromARGB(
            255,
            msg.color.r,
            msg.color.g,
            msg.color.b,
          ),
        ),
      ]);
    } else if (msg.type == LiveMessageType.online) {
      online.value = msg.data;
    } else if (msg.type == LiveMessageType.superChat) {
      superChats.add(msg.data);
    }
  }

  /// 添加一条系统消息
  void addSysMsg(String msg) {
    messages.add(
      LiveMessage(
        type: LiveMessageType.chat,
        userName: "LiveSysMessage",
        message: msg,
        color: LiveMessageColor.white,
      ),
    );
  }

  /// 接收到WebSocket关闭信息
  void onWSClose(String msg) {
    addSysMsg(msg);
  }

  /// WebSocket准备就绪
  void onWSReady() {
    addSysMsg("弹幕服务器连接正常");
  }

  /// 加载直播间信息
  Future<void> loadData() async {
    _playUrlLookupToken += 1;
    _resetPlaybackRecovery();
    final generation = ++_streamOperationGeneration;
    _streamLoadGeneration = generation;
    _cancelPlaybackStabilityCheck();
    try {
      SmartDialog.showLoading(msg: "");
      loadError.value = false;
      error = null;
      _loadErrorStackTrace = null;
      update();
      addSysMsg("正在读取直播间信息");
      final roomDetail = await site.liveSite.getRoomDetail(roomId: roomId);
      if (!_isStreamOperationCurrent(generation)) {
        return;
      }
      detail.value = roomDetail;

      if (site.id == Constant.kDouyin) {
        // 1.6.0之前收藏的WebRid
        // 1.6.0收藏的RoomID
        // 1.6.0之后改回WebRid
        if (detail.value!.roomId != roomId) {
          var oldId = roomId;
          rxRoomId.value = detail.value!.roomId;
          if (followed.value) {
            // 更新关注列表
            DBService.instance.deleteFollow("${site.id}_$oldId");
            DBService.instance.addFollow(
              FollowUser(
                id: "${site.id}_$roomId",
                roomId: roomId,
                siteId: site.id,
                userName: detail.value!.userName,
                face: detail.value!.userAvatar,
                addTime: DateTime.now(),
              ),
            );
          } else {
            followed.value =
                DBService.instance.getFollowExist("${site.id}_$roomId");
          }
        }
      }

      getSuperChatMessage();

      addHistory();
      // 确认房间关注状态
      followed.value = DBService.instance.getFollowExist("${site.id}_$roomId");
      online.value = detail.value!.online;
      liveStatus.value = detail.value!.status || detail.value!.isRecord;
      if (liveStatus.value) {
        await getPlayQualites(operationGeneration: generation);
      } else {
        await player.stop();
        if (_isStreamOperationCurrent(generation)) {
          await WakelockPlus.disable();
        }
      }
      if (!_isStreamOperationCurrent(generation)) {
        return;
      }
      if (detail.value!.isRecord) {
        addSysMsg("当前主播未开播，正在轮播录像");
      }
      addSysMsg("开始连接弹幕服务器");
      initDanmau();
      liveDanmaku.start(detail.value?.danmakuData);
      startLiveDurationTimer(); // 启动开播时长定时器
    } catch (e, stackTrace) {
      if (!_isStreamOperationCurrent(generation)) {
        return;
      }
      Log.logPrint(e);
      //SmartDialog.showToast(e.toString());
      loadError.value = true;
      error = e;
      _loadErrorStackTrace = stackTrace;
    } finally {
      if (_streamLoadGeneration == generation) {
        _streamLoadGeneration = null;
      }
      _checkPendingPlaybackFailure(generation);
      SmartDialog.dismiss(status: SmartStatus.loading);
    }
  }

  /// 初始化播放器
  Future<void> getPlayQualites({
    int? operationGeneration,
    bool preserveQuality = false,
    bool preserveLine = false,
    bool resetRetryCount = true,
  }) async {
    if (operationGeneration == null) {
      _resetPlaybackRecovery();
    }
    final generation = operationGeneration ?? ++_streamOperationGeneration;
    if (!_isStreamOperationCurrent(generation)) {
      return;
    }
    if (operationGeneration == null) {
      _streamLoadGeneration = generation;
    }
    _cancelPlaybackStabilityCheck();
    final selectedQuality = currentQualityInfo.value;

    try {
      var playQualites =
          await site.liveSite.getPlayQualites(detail: detail.value!);
      if (!_isStreamOperationCurrent(generation)) {
        return;
      }

      if (playQualites.isEmpty) {
        throw StateError("无法读取播放清晰度");
      }
      var qualityLevel = await getQualityLevel();
      if (!_isStreamOperationCurrent(generation)) {
        return;
      }
      qualites.value = playQualites;
      final selectedIndex = preserveQuality
          ? playQualites.indexWhere((item) => item.quality == selectedQuality)
          : -1;
      if (selectedIndex >= 0) {
        currentQuality = selectedIndex;
      } else if (qualityLevel == 2) {
        //最高
        currentQuality = 0;
      } else if (qualityLevel == 0) {
        //最低
        currentQuality = playQualites.length - 1;
      } else {
        //中间值
        int middle = (playQualites.length / 2).floor();
        currentQuality = middle;
      }

      await getPlayUrl(
        operationGeneration: generation,
        resetRetryCount: resetRetryCount,
        preserveLine: preserveLine,
      );
    } catch (e) {
      if (!_isStreamOperationCurrent(generation)) {
        return;
      }
      Log.logPrint(e);
      errorMsg.value = "无法读取播放数据，请刷新重试";
      if (operationGeneration != null) {
        rethrow;
      }
      SmartDialog.showToast("无法读取播放清晰度");
    } finally {
      if (operationGeneration == null && _streamLoadGeneration == generation) {
        _streamLoadGeneration = null;
        _checkPendingPlaybackFailure(generation);
      }
    }
  }

  Future<int> getQualityLevel() async {
    var qualityLevel = AppSettingsController.instance.qualityLevel.value;
    try {
      var connectivityResult = await (Connectivity().checkConnectivity());
      if (connectivityResult.first == ConnectivityResult.mobile) {
        qualityLevel =
            AppSettingsController.instance.qualityLevelCellular.value;
      }
    } catch (e) {
      Log.logPrint(e);
    }
    return qualityLevel;
  }

  /// 获取播放地址并初始化播放列表。
  ///
  /// [resetRetryCount] 为 true 时重置错误重试计数（正常首播/切清晰度场景）；
  /// 由错误恢复触发时应传 false，避免刷新地址后重新补满重试预算。
  Future<void> getPlayUrl({
    bool resetRetryCount = true,
    int? operationGeneration,
    bool preserveLine = false,
  }) async {
    if (operationGeneration == null) {
      _resetPlaybackRecovery();
    }
    final generation = operationGeneration ?? ++_streamOperationGeneration;
    if (!_isStreamOperationCurrent(generation) ||
        detail.value == null ||
        currentQuality < 0 ||
        currentQuality >= qualites.length) {
      return;
    }
    if (operationGeneration == null) {
      _streamLoadGeneration = generation;
    }
    _cancelPlaybackStabilityCheck();
    final quality = qualites[currentQuality];
    final previousLineIndex = currentLineIndex;
    final lookupToken = ++_playUrlLookupToken;
    final updates = StreamIterator(site.liveSite.getPlayUrlUpdates(
      detail: detail.value!,
      quality: quality,
    ));
    var fetchingBackups = false;
    try {
      if (!await updates.moveNext()) {
        throw StateError("无法读取播放地址");
      }
      final playUrl = updates.current;
      if (!_isStreamOperationCurrent(generation)) {
        return;
      }
      if (playUrl.urls.isEmpty) {
        throw StateError("无法读取播放地址");
      }

      // 保留旧线路直到新地址就绪，避免结束事件把临时空列表误判为关播。
      final revision = ++_playUrlRevision;
      playUrls.value = List.of(playUrl.urls);
      playHeaders = playUrl.headers;
      currentQualityInfo.value = quality.quality;
      currentLineIndex = preserveLine &&
              previousLineIndex >= 0 &&
              previousLineIndex < playUrl.urls.length
          ? previousLineIndex
          : 0;
      if (resetRetryCount) {
        mediaErrorRetryCount = 0;
      }
      await initPlaylist(operationGeneration: generation);
      if (_isPlayUrlLookupCurrent(lookupToken, revision)) {
        fetchingBackups = true;
        unawaited(_appendPlayUrlUpdates(updates, lookupToken, revision));
      }
    } catch (failure) {
      if (operationGeneration != null) {
        rethrow;
      }
      if (_isStreamOperationCurrent(generation)) {
        Log.logPrint(failure);
        errorMsg.value = "无法读取播放地址，请刷新重试";
      }
    } finally {
      if (!fetchingBackups) {
        // Cancellation must not hold the loading state while the stream unwinds.
        unawaited(updates.cancel());
      }
      if (operationGeneration == null && _streamLoadGeneration == generation) {
        _streamLoadGeneration = null;
        _checkPendingPlaybackFailure(generation);
      }
    }
  }

  Future<void> _appendPlayUrlUpdates(
    StreamIterator<LivePlayUrl> updates,
    int lookupToken,
    int revision,
  ) async {
    try {
      while (_isPlayUrlLookupCurrent(lookupToken, revision) &&
          await updates.moveNext()) {
        if (!_isPlayUrlLookupCurrent(lookupToken, revision)) {
          return;
        }
        final update = updates.current;
        if (update.urls.length < playUrls.length ||
            !mapEquals(update.headers, playHeaders) ||
            !listEquals(update.urls.take(playUrls.length).toList(), playUrls)) {
          Log.d("忽略与当前播放列表不一致的备用线路");
          return;
        }
        // Append under the same lock as open/stop/dispose. Never reopen the
        // active stream when a backup arrives, including after a room change.
        final appended = await NativePlayer.lock.synchronized(() async {
          if (!_isPlayUrlLookupCurrent(lookupToken, revision) ||
              !_matchesPlayUrls(player.state.playlist)) {
            return false;
          }
          final native = player.platform as NativePlayer;
          while (playUrls.length < update.urls.length) {
            if (!_isPlayUrlLookupCurrent(lookupToken, revision)) {
              return false;
            }
            final url = update.urls[playUrls.length];
            await native.add(_playMedia(url), synchronized: false);
            // add may finish after pause or a new selection. Keep the same
            // installed list in sync, but never modify a replacement URL list.
            if (_playUrlRevision != revision) {
              return false;
            }
            playUrls.add(url);
            if (!_isPlayUrlLookupCurrent(lookupToken, revision)) {
              return false;
            }
          }
          return true;
        });
        if (!appended) {
          return;
        }
        syncPlayLine();
      }
    } catch (failure) {
      // A failed backup must not turn healthy foreground playback into a reload.
      if (_isPlayUrlLookupCurrent(lookupToken, revision)) {
        Log.d("获取备用线路失败，保留当前播放：$failure");
      }
    } finally {
      await updates.cancel();
    }
  }

  bool _isPlayUrlLookupCurrent(int lookupToken, int revision) {
    // Selecting or retrying an installed entry must not discard its backups.
    return lookupToken == _playUrlLookupToken &&
        revision == _playUrlRevision &&
        !isBackground &&
        !isClosed &&
        !_playbackRecoveryStopped;
  }

  void _cancelDouyuPlaybackRefresh() {
    final refresh = _douyuPlaybackRefresh;
    _douyuPlaybackRefresh = null;
    if (refresh != null) {
      refresh.cancelled = true;
      refresh.expiryTimer?.cancel();
      final updates = refresh.updates;
      if (updates != null) {
        unawaited(updates.cancel());
      }
    }
  }

  bool _isDouyuPlaybackRefreshCurrent(_DouyuPlaybackRefresh refresh) {
    return identical(refresh, _douyuPlaybackRefresh) &&
        !refresh.cancelled &&
        site.id == Constant.kDouyu &&
        roomId == refresh.roomId &&
        currentQualityInfo.value == refresh.qualityName &&
        _isPlayUrlLookupCurrent(refresh.lookupToken, refresh.revision);
  }

  void _startDouyuPlaybackRefresh() {
    if (site.id != Constant.kDouyu ||
        isBackground ||
        isClosed ||
        _playbackRecoveryStopped ||
        !liveStatus.value ||
        detail.value == null ||
        currentQuality < 0 ||
        currentQuality >= qualites.length ||
        _douyuPlaybackRefresh != null) {
      return;
    }
    // Stop appending backups signed with the old room data. Ordinary retries
    // keep this independent lookup alive; manual changes invalidate it.
    final refresh = _DouyuPlaybackRefresh(
      roomId: roomId,
      qualityName: currentQualityInfo.value,
      lookupToken: ++_playUrlLookupToken,
      revision: _playUrlRevision,
    );
    _douyuPlaybackRefresh = refresh;
    Log.d("斗鱼开始后台更新播放地址，保留当前连接");
    refresh.ready = _prepareDouyuPlaybackRefresh(refresh);
  }

  Future<void> _prepareDouyuPlaybackRefresh(
      _DouyuPlaybackRefresh refresh) async {
    try {
      await _fetchDouyuPlaybackRefresh(refresh).timeout(_douyuRefreshTimeout);
    } catch (failure) {
      if (_isDouyuPlaybackRefreshCurrent(refresh)) {
        Log.d("斗鱼后台更新播放地址失败，沿用有限重试：$failure");
      }
      refresh.cancelled = true;
      final updates = refresh.updates;
      if (updates != null) {
        unawaited(updates.cancel());
      }
    }
  }

  Future<void> _fetchDouyuPlaybackRefresh(_DouyuPlaybackRefresh refresh) async {
    final liveSite = site.liveSite;
    // DouyuSign is stored in detail.data. Refresh it before requesting URLs;
    // requesting more CDNs with the old detail can reuse an expired signature.
    final roomDetail = await liveSite.getRoomDetail(roomId: refresh.roomId);
    if (!_isDouyuPlaybackRefreshCurrent(refresh)) {
      return;
    }
    if (!roomDetail.status && !roomDetail.isRecord) {
      throw StateError("斗鱼房间当前未开播");
    }
    final qualities = await liveSite.getPlayQualites(detail: roomDetail);
    if (!_isDouyuPlaybackRefreshCurrent(refresh)) {
      return;
    }
    if (qualities.isEmpty) {
      throw StateError("无法读取斗鱼播放清晰度");
    }
    var qualityIndex =
        qualities.indexWhere((item) => item.quality == refresh.qualityName);
    if (qualityIndex < 0) {
      final level = await getQualityLevel();
      if (!_isDouyuPlaybackRefreshCurrent(refresh)) {
        return;
      }
      qualityIndex = level == 2
          ? 0
          : level == 0
              ? qualities.length - 1
              : qualities.length ~/ 2;
    }
    final updates = StreamIterator(liveSite.getPlayUrlUpdates(
      detail: roomDetail,
      quality: qualities[qualityIndex],
    ));
    refresh.updates = updates;
    if (!await updates.moveNext()) {
      throw StateError("无法读取斗鱼播放地址");
    }
    if (!_isDouyuPlaybackRefreshCurrent(refresh)) {
      return;
    }
    final playUrl = updates.current;
    if (playUrl.urls.isEmpty) {
      throw StateError("无法读取斗鱼播放地址");
    }
    refresh.detail = roomDetail;
    refresh.qualities = qualities;
    refresh.qualityIndex = qualityIndex;
    refresh.playUrl = LivePlayUrl(
      urls: List.of(playUrl.urls),
      headers: playUrl.headers == null ? null : Map.of(playUrl.headers!),
    );
    refresh.expiryTimer = Timer(_douyuPreparedUrlMaxAge, () {
      if (identical(refresh, _douyuPlaybackRefresh)) {
        _cancelDouyuPlaybackRefresh();
      }
    });
    Log.d("斗鱼新播放地址已就绪，等待下一次明确断流后使用");
  }

  Future<bool> _useDouyuPlaybackRefresh(int generation,
      {bool waitForReady = false}) async {
    final refresh = _douyuPlaybackRefresh;
    if (refresh == null || !_isDouyuPlaybackRefreshCurrent(refresh)) {
      return false;
    }
    final position = player.state.position;
    final lineIndex = player.state.playlist.index;
    if (waitForReady) {
      await refresh.ready;
    }
    if (!_isStreamOperationCurrent(generation)) {
      return false;
    }
    if (waitForReady && _hasPlaybackResumed(position, lineIndex)) {
      Log.d("等待斗鱼新地址期间播放已恢复，保留当前连接");
      return true;
    }
    if (!_isDouyuPlaybackRefreshCurrent(refresh) || refresh.playUrl == null) {
      return false;
    }
    // The lookup only prepares data. Only a confirmed playback failure is
    // allowed to install it, so a healthy backup never gets reopened on arrival.
    _douyuPlaybackRefresh = null;
    refresh.expiryTimer?.cancel();
    final lookupToken = ++_playUrlLookupToken;
    final revision = ++_playUrlRevision;
    final playUrl = refresh.playUrl!;
    detail.value = refresh.detail;
    online.value = refresh.detail!.online;
    qualites.value = refresh.qualities!;
    currentQuality = refresh.qualityIndex;
    currentQualityInfo.value = qualites[currentQuality].quality;
    playUrls.value = List.of(playUrl.urls);
    playHeaders = playUrl.headers;
    currentLineIndex = 0;
    var fetchingBackups = false;
    try {
      Log.d("斗鱼断流后使用后台准备的新地址，重试次数：$mediaErrorRetryCount");
      await initPlaylist(operationGeneration: generation);
      if (_isPlayUrlLookupCurrent(lookupToken, revision)) {
        fetchingBackups = true;
        unawaited(
            _appendPlayUrlUpdates(refresh.updates!, lookupToken, revision));
      }
      return true;
    } finally {
      if (!fetchingBackups) {
        unawaited(refresh.updates!.cancel());
      }
    }
  }

  bool _hasPlaybackResumed(Duration position, int lineIndex) {
    final state = player.state;
    return state.playing &&
        !state.completed &&
        _matchesPlayUrls(state.playlist) &&
        (state.position > position || state.playlist.index != lineIndex);
  }

  Future<void> changePlayLine(int index, {int? operationGeneration}) async {
    if (index < 0 || index >= playUrls.length) {
      return;
    }
    if (operationGeneration == null) {
      _resetPlaybackRecovery();
    }
    final generation = operationGeneration ?? ++_streamOperationGeneration;
    if (!_isStreamOperationCurrent(generation)) {
      return;
    }
    _streamLoadGeneration = generation;
    _cancelPlaybackStabilityCheck();
    currentLineIndex = index;
    //重置错误次数
    mediaErrorRetryCount = 0;
    try {
      await _jumpToPlayLine(generation);
    } catch (failure) {
      if (operationGeneration != null) {
        rethrow;
      }
      if (_isStreamOperationCurrent(generation)) {
        Log.logPrint(failure);
        errorMsg.value = "切换线路失败，请刷新重试";
      }
    } finally {
      if (_streamLoadGeneration == generation) {
        _streamLoadGeneration = null;
      }
      _checkPendingPlaybackFailure(generation);
    }
  }

  Future<void> initPlaylist({required int operationGeneration}) async {
    if (!_isStreamOperationCurrent(operationGeneration)) {
      return;
    }
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    errorMsg.value = "";

    if (currentLineIndex < 0 || currentLineIndex >= playUrls.length) {
      return;
    }
    final playlist = Playlist(
      playUrls.map(_playMedia).toList(),
      index: currentLineIndex,
    );

    // 初始化播放器并设置 ao 参数
    await initializePlayer();
    if (!_isStreamOperationCurrent(operationGeneration)) {
      return;
    }

    await player.open(playlist);
  }

  Future<void> _jumpToPlayLine(int generation) async {
    if (!_isStreamOperationCurrent(generation) ||
        currentLineIndex < 0 ||
        currentLineIndex >= playUrls.length) {
      return;
    }
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    errorMsg.value = "";
    if (!_matchesPlayUrls(player.state.playlist)) {
      // 新地址已就绪但列表尚未加载时，选线需要先安装这份新列表。
      await initPlaylist(operationGeneration: generation);
      return;
    }
    // Restart the selected live entry without seeking the ended stream.
    await selectLivePlaylistLine(
      currentLineIndex,
      isCurrent: () => _isStreamOperationCurrent(generation),
    );
  }

  Future<void> setPlayer() async {
    await changePlayLine(currentLineIndex);
  }

  bool _isStreamOperationCurrent(int generation) {
    return generation == _streamOperationGeneration &&
        !isBackground &&
        !isClosed;
  }

  @override
  Future<void> mediaEnd() async {
    // completed 流可能仍在派发旧连接事件，以播放器的当前状态为准。
    if (!_playbackRecoveryStopped && player.state.completed) {
      _cancelPlaybackErrorCheck();
      await _recoverPlayback();
    }
  }

  int mediaErrorRetryCount = 0;
  @override
  Future<void> mediaError(String error) {
    if (isClosed || !liveStatus.value || _playbackRecoveryStopped) {
      return Future<void>.value();
    }
    if (_isChangingStream || player.state.completed) {
      return _recoverPlayback(error: error);
    }
    if (isBackground) {
      _resumeStreamPending = true;
      return Future<void>.value();
    }
    if (!player.state.playing) {
      return Future<void>.value();
    }
    final existingCheck = _playbackErrorCheck;
    if (existingCheck != null) {
      return existingCheck.future;
    }

    // media_kit 将部分 mpv 日志也发到 error 流，只有停止推进时才重连。
    final generation = _streamOperationGeneration;
    var position = player.state.position;
    var lineIndex = player.state.playlist.index;
    var stalledChecks = 0;
    var advancingChecks = 0;
    final check = Completer<void>();
    _playbackErrorCheck = check;
    _playbackErrorTimer =
        Timer.periodic(const Duration(seconds: 1), (timer) async {
      if (!_isStreamOperationCurrent(generation) ||
          !liveStatus.value ||
          _playbackRecoveryStopped ||
          (!player.state.completed && !player.state.playing)) {
        _cancelPlaybackErrorCheck();
        return;
      }
      final state = player.state;
      final nextPosition = state.position;
      if (state.playlist.index != lineIndex) {
        stalledChecks = 0;
        advancingChecks = 0;
      } else if (nextPosition > position) {
        stalledChecks = 0;
        advancingChecks += 1;
      } else {
        stalledChecks += 1;
        advancingChecks = 0;
      }
      position = nextPosition;
      lineIndex = state.playlist.index;
      if (!player.state.completed && stalledChecks < 5 && advancingChecks < 5) {
        return;
      }
      timer.cancel();
      _playbackErrorTimer = null;
      _playbackErrorCheck = null;
      try {
        if (player.state.completed || stalledChecks >= 5) {
          Log.d("错误日志后播放连续5秒未推进，开始恢复：$error");
          await _recoverPlayback(error: error);
        } else {
          Log.d("错误日志后播放持续推进，保留当前连接：$error");
        }
      } finally {
        if (!check.isCompleted) {
          check.complete();
        }
      }
    });
    return check.future;
  }

  Future<void> _recoverPlayback({String? error}) async {
    if (isClosed || !liveStatus.value || _playbackRecoveryStopped) {
      return;
    }
    if (_isChangingStream) {
      if (_pendingPlaybackFailureGeneration != _streamOperationGeneration) {
        _pendingPlaybackError = null;
      }
      _pendingPlaybackFailureGeneration = _streamOperationGeneration;
      _pendingPlaybackError ??= error;
      return;
    }
    _cancelPlaybackStabilityCheck();
    if (isBackground) {
      _resumeStreamPending = true;
      return;
    }
    _cancelPlaybackErrorCheck();
    syncPlayLine(recoverNativeFailover: false);
    final failurePosition = player.state.position;
    final failureLineIndex = player.state.playlist.index;
    final generation = ++_streamOperationGeneration;
    _mediaRecoveryGeneration = generation;
    try {
      while (_isStreamOperationCurrent(generation)) {
        if (mediaErrorRetryCount >= _maxPlaybackRetries) {
          await _stopPlaybackRecovery(generation);
          return;
        }
        mediaErrorRetryCount += 1;
        Log.d("直播流断开，重试次数：$mediaErrorRetryCount，原因：${error ?? '播放结束'}");
        try {
          if (site.id == Constant.kDouyu) {
            // A lookup started by an earlier failure may already have a fresh
            // first CDN. Consume it before retrying another expired entry.
            if (await _useDouyuPlaybackRefresh(generation)) {
              return;
            }
            if (!_isStreamOperationCurrent(generation)) {
              return;
            }
            if (_hasPlaybackResumed(failurePosition, failureLineIndex)) {
              return;
            }
            _startDouyuPlaybackRefresh();
          }
          if (mediaErrorRetryCount == 2) {
            final position = player.state.position;
            final lineIndex = player.state.playlist.index;
            await Future<void>.delayed(const Duration(seconds: 1));
            if (!_isStreamOperationCurrent(generation)) {
              return;
            }
            final state = player.state;
            final changedLine = state.playlist.index != lineIndex &&
                state.playlist.index >= 0 &&
                state.playlist.index < playUrls.length &&
                _matchesPlayUrls(state.playlist);
            if (state.playing &&
                !state.completed &&
                (state.position > position || changedLine)) {
              Log.d("等待重试期间播放已恢复或原生已切线，保留当前连接");
              return;
            }
          }
          if (!_isStreamOperationCurrent(generation)) {
            return;
          }
          if (site.id == Constant.kDouyu &&
              _hasPlaybackResumed(failurePosition, failureLineIndex)) {
            return;
          }
          if (site.id == Constant.kDouyu &&
              await _useDouyuPlaybackRefresh(generation,
                  waitForReady: mediaErrorRetryCount >= 3)) {
            return;
          }
          if (!_isStreamOperationCurrent(generation)) {
            return;
          }
          if (mediaErrorRetryCount <= 2 &&
              currentLineIndex >= 0 &&
              currentLineIndex < playUrls.length) {
            if (site.id == Constant.kDouyu) {
              currentLineIndex = (currentLineIndex + 1) % playUrls.length;
            }
            await _jumpToPlayLine(generation);
          } else {
            await _refreshPlaybackData(generation, preserveLine: true);
          }
          return;
        } catch (failure) {
          if (!_isStreamOperationCurrent(generation)) {
            return;
          }
          Log.logPrint(failure);
          addSysMsg("恢复播放失败：$failure");
          // 本次操作已明确失败，丢弃其回调，再使用剩余的有限重试预算。
          _pendingPlaybackFailureGeneration = null;
          _pendingPlaybackError = null;
        }
      }
    } finally {
      if (_mediaRecoveryGeneration == generation) {
        _mediaRecoveryGeneration = null;
      }
      if (_isStreamOperationCurrent(generation) &&
          errorMsg.value.isNotEmpty &&
          (player.state.completed || !player.state.playing)) {
        await WakelockPlus.disable();
      }
      _checkPendingPlaybackFailure(_streamOperationGeneration);
    }
  }

  Future<void> _stopPlaybackRecovery(int generation, {String? message}) async {
    if (!_isStreamOperationCurrent(generation)) {
      return;
    }
    // 先锁定，避免 stop 产生的结束或错误事件再次启动恢复。
    _playbackRecoveryStopped = true;
    _cancelDouyuPlaybackRefresh();
    _resumeStreamPending = false;
    _cancelPlaybackRecovery();
    _pendingPlaybackFailureGeneration = null;
    _pendingPlaybackError = null;
    errorMsg.value = message ?? "直播流已断开，已自动重试$_maxPlaybackRetries次，请手动刷新";
    try {
      await player.stop();
    } catch (failure) {
      Log.logPrint(failure);
    }
    if (_isStreamOperationCurrent(generation)) {
      await WakelockPlus.disable();
    }
  }

  Future<void> _refreshPlaybackData(int generation,
      {bool preserveLine = false}) async {
    _cancelDouyuPlaybackRefresh();
    final refreshedDetail = await site.liveSite.getRoomDetail(roomId: roomId);
    if (!_isStreamOperationCurrent(generation)) {
      return;
    }
    detail.value = refreshedDetail;
    online.value = refreshedDetail.online;
    liveStatus.value = refreshedDetail.status || refreshedDetail.isRecord;
    startLiveDurationTimer();
    if (!liveStatus.value) {
      await player.stop();
      if (_isStreamOperationCurrent(generation)) {
        await WakelockPlus.disable();
      }
      return;
    }
    await getPlayQualites(
      operationGeneration: generation,
      preserveQuality: true,
      preserveLine: preserveLine,
      resetRetryCount: false,
    );
  }

  void _checkPendingPlaybackFailure(int generation) {
    if (_playbackRecoveryStopped) {
      return;
    }
    if (_isStreamOperationCurrent(generation)) {
      // 切流期间忽略的播放列表事件，在操作完成后按当前状态补同步。
      syncPlayLine();
      onPlayingChanged(player.state.playing);
    }
    if (_pendingPlaybackFailureGeneration != generation ||
        !_isStreamOperationCurrent(generation) ||
        _isChangingStream) {
      return;
    }
    final error = _pendingPlaybackError;
    _pendingPlaybackFailureGeneration = null;
    _pendingPlaybackError = null;
    if (errorMsg.value.isNotEmpty) {
      return;
    }
    // 重开期间的错误也先检查进度，避免 START_FILE 的 playing 提前置真。
    if (player.state.completed) {
      unawaited(_recoverPlayback(error: error));
    } else if (error != null) {
      unawaited(mediaError(error));
    }
  }

  @override
  void onPlayingChanged(bool playing) {
    if (!playing ||
        !liveStatus.value ||
        _playbackRecoveryStopped ||
        mediaErrorRetryCount == 0 ||
        !_isStreamOperationCurrent(_streamOperationGeneration) ||
        _isChangingStream ||
        errorMsg.value.isNotEmpty) {
      _cancelPlaybackStabilityCheck();
      return;
    }
    if (_playbackStableTimer != null &&
        _playbackStableGeneration == _streamOperationGeneration) {
      return;
    }
    _cancelPlaybackStabilityCheck();
    final generation = _streamOperationGeneration;
    _playbackStableGeneration = generation;
    var position = player.state.position;
    var lineIndex = player.state.playlist.index;
    var stableChecks = 0;
    // 此处只恢复重试预算；没有明确错误或结束事件时，绝不主动重载。
    _playbackStableTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!_isStreamOperationCurrent(generation) ||
          !liveStatus.value ||
          _playbackRecoveryStopped ||
          !player.state.playing ||
          _isChangingStream ||
          errorMsg.value.isNotEmpty) {
        _cancelPlaybackStabilityCheck();
        return;
      }
      final state = player.state;
      final sameLine = state.playlist.index == lineIndex;
      final advancing = state.position > position;
      final interrupted = _playbackStabilityInterrupted;
      _playbackStabilityInterrupted = false;
      if (sameLine &&
          !interrupted &&
          advancing &&
          !state.buffering &&
          !state.completed) {
        stableChecks += 1;
        if (stableChecks >= 10) {
          mediaErrorRetryCount = 0;
          _cancelPlaybackStabilityCheck();
        }
      } else {
        stableChecks = 0;
      }
      position = state.position;
      lineIndex = state.playlist.index;
    });
  }

  void _cancelPlaybackStabilityCheck() {
    _playbackStableTimer?.cancel();
    _playbackStableTimer = null;
    _playbackStableGeneration = null;
    _playbackStabilityInterrupted = false;
  }

  @override
  void onBufferingChanged(bool buffering) {
    onPlayingChanged(player.state.playing);
    if (buffering && _playbackStableTimer != null) {
      _playbackStabilityInterrupted = true;
    }
  }

  /// 读取SC
  void getSuperChatMessage() async {
    try {
      var sc =
          await site.liveSite.getSuperChatMessage(roomId: detail.value!.roomId);
      superChats.addAll(sc);
    } catch (e) {
      Log.logPrint(e);
      addSysMsg("SC读取失败");
    }
  }

  /// 移除掉已到期的SC
  void removeSuperChats() async {
    var now = DateTime.now().millisecondsSinceEpoch;
    superChats.value = superChats
        .where((x) => x.endTime.millisecondsSinceEpoch > now)
        .toList();
  }

  /// 添加历史记录
  void addHistory() {
    if (detail.value == null) {
      return;
    }
    var id = "${site.id}_$roomId";
    var history = DBService.instance.getHistory(id);
    if (history != null) {
      history.updateTime = DateTime.now();
    }
    history ??= History(
      id: id,
      roomId: roomId,
      siteId: site.id,
      userName: detail.value?.userName ?? "",
      face: detail.value?.userAvatar ?? "",
      updateTime: DateTime.now(),
    );

    DBService.instance.addOrUpdateHistory(history);
  }

  /// 关注用户
  void followUser() {
    if (detail.value == null) {
      return;
    }
    var id = "${site.id}_$roomId";
    DBService.instance.addFollow(
      FollowUser(
        id: id,
        roomId: roomId,
        siteId: site.id,
        userName: detail.value?.userName ?? "",
        face: detail.value?.userAvatar ?? "",
        addTime: DateTime.now(),
      ),
    );
    followed.value = true;
    EventBus.instance.emit(Constant.kUpdateFollow, id);
  }

  /// 取消关注用户
  void removeFollowUser() async {
    if (detail.value == null) {
      return;
    }
    if (!await Utils.showAlertDialog("确定要取消关注该用户吗？", title: "取消关注")) {
      return;
    }

    var id = "${site.id}_$roomId";
    DBService.instance.deleteFollow(id);
    followed.value = false;
    EventBus.instance.emit(Constant.kUpdateFollow, id);
  }

  void share() {
    if (detail.value == null) {
      return;
    }
    SharePlus.instance.share(ShareParams(uri: Uri.parse(detail.value!.url)));
  }

  void copyUrl() {
    if (detail.value == null) {
      return;
    }
    Utils.copyToClipboard(detail.value!.url);
    SmartDialog.showToast("已复制直播间链接");
  }

  /// 复制新生成的直播流
  void copyPlayUrl() async {
    // 未开播不复制
    if (!liveStatus.value) {
      return;
    }
    var playUrl = await site.liveSite
        .getPlayUrls(detail: detail.value!, quality: qualites[currentQuality]);
    if (playUrl.urls.isEmpty) {
      SmartDialog.showToast("无法读取播放地址");
      return;
    }
    Utils.copyToClipboard(playUrl.urls.first);
    SmartDialog.showToast("已复制播放直链");
  }

  /// 底部打开播放器设置
  void showDanmuSettingsSheet() {
    Utils.showBottomSheet(
      title: "弹幕设置",
      child: ListView(
        padding: AppStyle.edgeInsetsA12,
        children: [
          DanmuSettingsView(
            danmakuController: danmakuController,
            onTapDanmuShield: () {
              Get.back();
              showDanmuShield();
            },
          ),
        ],
      ),
    );
  }

  void showVolumeSlider(BuildContext targetContext) {
    SmartDialog.showAttach(
      targetContext: targetContext,
      alignment: Alignment.topCenter,
      displayTime: const Duration(seconds: 3),
      maskColor: const Color(0x00000000),
      builder: (context) {
        return Container(
          decoration: BoxDecoration(
            borderRadius: AppStyle.radius12,
            color: Theme.of(context).cardColor,
          ),
          padding: AppStyle.edgeInsetsA4,
          child: Obx(
            () => SizedBox(
              width: 200,
              child: Slider(
                min: 0,
                max: 100,
                value: AppSettingsController.instance.playerVolume.value,
                onChanged: (newValue) {
                  player.setVolume(newValue);
                  AppSettingsController.instance.setPlayerVolume(newValue);
                },
              ),
            ),
          ),
        );
      },
    );
  }

  void showQualitySheet() {
    Utils.showBottomSheet(
      title: "切换清晰度",
      child: RadioGroup(
        groupValue: currentQuality,
        onChanged: (e) {
          Get.back();
          currentQuality = e ?? 0;
          getPlayUrl();
        },
        child: ListView.builder(
          itemCount: qualites.length,
          itemBuilder: (_, i) {
            var item = qualites[i];
            return RadioListTile(
              value: i,
              title: Text(item.quality),
            );
          },
        ),
      ),
    );
  }

  void showPlayUrlsSheet() {
    Utils.showBottomSheet(
      title: "切换线路",
      child: RadioGroup(
        groupValue: currentLineIndex,
        onChanged: (e) {
          Get.back();
          //currentLineIndex = i;
          //setPlayer();
          changePlayLine(e ?? 0);
        },
        child: ListView.builder(
          itemCount: playUrls.length,
          itemBuilder: (_, i) {
            return RadioListTile(
              value: i,
              title: Text("线路${i + 1}"),
              secondary: Text(
                playUrls[i].contains(".flv") ? "FLV" : "HLS",
              ),
            );
          },
        ),
      ),
    );
  }

  void showPlayerSettingsSheet() {
    Utils.showBottomSheet(
      title: "画面尺寸",
      child: Obx(
        () => RadioGroup(
          groupValue: AppSettingsController.instance.scaleMode.value,
          onChanged: (e) {
            AppSettingsController.instance.setScaleMode(e ?? 0);
            updateScaleMode();
          },
          child: ListView(
            padding: AppStyle.edgeInsetsV12,
            children: const [
              RadioListTile(
                value: 0,
                title: Text("适应"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 1,
                title: Text("拉伸"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 2,
                title: Text("铺满"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 3,
                title: Text("16:9"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 4,
                title: Text("4:3"),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ),
      ),
    );
  }

  void showDanmuShield() {
    TextEditingController keywordController = TextEditingController();

    void addKeyword() {
      if (keywordController.text.isEmpty) {
        SmartDialog.showToast("请输入关键词");
        return;
      }

      AppSettingsController.instance
          .addShieldList(keywordController.text.trim());
      keywordController.text = "";
    }

    Utils.showBottomSheet(
      title: "关键词屏蔽",
      child: ListView(
        padding: AppStyle.edgeInsetsA12,
        children: [
          TextField(
            controller: keywordController,
            decoration: InputDecoration(
              contentPadding: AppStyle.edgeInsetsH12,
              border: const OutlineInputBorder(),
              hintText: "请输入关键词",
              suffixIcon: TextButton.icon(
                onPressed: addKeyword,
                icon: const Icon(Icons.add),
                label: const Text("添加"),
              ),
            ),
            onSubmitted: (e) {
              addKeyword();
            },
          ),
          AppStyle.vGap12,
          Obx(
            () => Text(
              "已添加${AppSettingsController.instance.shieldList.length}个关键词（点击移除）",
              style: Get.textTheme.titleSmall,
            ),
          ),
          AppStyle.vGap12,
          Obx(
            () => Wrap(
              runSpacing: 12,
              spacing: 12,
              children: AppSettingsController.instance.shieldList
                  .map(
                    (item) => InkWell(
                      borderRadius: AppStyle.radius24,
                      onTap: () {
                        AppSettingsController.instance.removeShieldList(item);
                      },
                      child: Container(
                        decoration: BoxDecoration(
                          border: Border.all(color: Colors.grey),
                          borderRadius: AppStyle.radius24,
                        ),
                        padding: AppStyle.edgeInsetsH12.copyWith(
                          top: 4,
                          bottom: 4,
                        ),
                        child: Text(
                          item,
                          style: Get.textTheme.bodyMedium,
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        ],
      ),
    );
  }

  void showFollowUserSheet() {
    Utils.showBottomSheet(
      title: "关注列表",
      child: Obx(
        () => Stack(
          children: [
            RefreshIndicator(
              onRefresh: FollowService.instance.loadData,
              child: ListView.builder(
                itemCount: FollowService.instance.liveList.length,
                itemBuilder: (_, i) {
                  var item = FollowService.instance.liveList[i];
                  return Obx(
                    () => FollowUserItem(
                      item: item,
                      playing: rxSite.value.id == item.siteId &&
                          rxRoomId.value == item.roomId,
                      onTap: () {
                        Get.back();
                        resetRoom(
                          Sites.allSites[item.siteId]!,
                          item.roomId,
                        );
                      },
                    ),
                  );
                },
              ),
            ),
            if (Platform.isLinux || Platform.isWindows || Platform.isMacOS)
              Positioned(
                right: 12,
                bottom: 12,
                child: Obx(
                  () => DesktopRefreshButton(
                    refreshing: FollowService.instance.updating.value,
                    onPressed: FollowService.instance.loadData,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void showAutoExitSheet() {
    if (AppSettingsController.instance.autoExitEnable.value &&
        !delayAutoExit.value) {
      SmartDialog.showToast("已设置了全局定时关闭");
      return;
    }
    Utils.showBottomSheet(
      title: "定时关闭",
      child: ListView(
        children: [
          Obx(
            () => SwitchListTile(
              title: Text(
                "启用定时关闭",
                style: Get.textTheme.titleMedium,
              ),
              value: autoExitEnable.value,
              onChanged: (e) {
                autoExitEnable.value = e;

                setAutoExit();
                //controller.setAutoExitEnable(e);
              },
            ),
          ),
          Obx(
            () => ListTile(
              enabled: autoExitEnable.value,
              title: Text(
                "自动关闭时间：${autoExitMinutes.value ~/ 60}小时${autoExitMinutes.value % 60}分钟",
                style: Get.textTheme.titleMedium,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                var value = await showTimePicker(
                  context: Get.context!,
                  initialTime: TimeOfDay(
                    hour: autoExitMinutes.value ~/ 60,
                    minute: autoExitMinutes.value % 60,
                  ),
                  initialEntryMode: TimePickerEntryMode.inputOnly,
                  builder: (_, child) {
                    return MediaQuery(
                      data: Get.mediaQuery.copyWith(
                        alwaysUse24HourFormat: true,
                      ),
                      child: child!,
                    );
                  },
                );
                if (value == null || (value.hour == 0 && value.minute == 0)) {
                  return;
                }
                var duration =
                    Duration(hours: value.hour, minutes: value.minute);
                autoExitMinutes.value = duration.inMinutes;
                AppSettingsController.instance
                    .setRoomAutoExitDuration(autoExitMinutes.value);
                //setAutoExitDuration(duration.inMinutes);
                setAutoExit();
              },
            ),
          ),
        ],
      ),
    );
  }

  void openNaviteAPP() async {
    var naviteUrl = "";
    var webUrl = "";
    if (site.id == Constant.kBiliBili) {
      naviteUrl = "bilibili://live/${detail.value?.roomId}";
      webUrl = "https://live.bilibili.com/${detail.value?.roomId}";
    } else if (site.id == Constant.kDouyin) {
      var args = detail.value?.danmakuData as DouyinDanmakuArgs;
      naviteUrl = "snssdk1128://webcast_room?room_id=${args.roomId}";
      webUrl = "https://live.douyin.com/${args.webRid}";
    } else if (site.id == Constant.kHuya) {
      var args = detail.value?.danmakuData as HuyaDanmakuArgs;
      naviteUrl =
          "yykiwi://homepage/index.html?banneraction=https%3A%2F%2Fdiy-front.cdn.huya.com%2Fzt%2Ffrontpage%2Fcc%2Fupdate.html%3Fhyaction%3Dlive%26channelid%3D${args.subSid}%26subid%3D${args.subSid}%26liveuid%3D${args.subSid}%26screentype%3D1%26sourcetype%3D0%26fromapp%3Dhuya_wap%252Fclick%252Fopen_app_guide%26&fromapp=huya_wap/click/open_app_guide";
      webUrl = "https://www.huya.com/${detail.value?.roomId}";
    } else if (site.id == Constant.kDouyu) {
      naviteUrl =
          "douyulink://?type=90001&schemeUrl=douyuapp%3A%2F%2Froom%3FliveType%3D0%26rid%3D${detail.value?.roomId}";
      webUrl = "https://www.douyu.com/${detail.value?.roomId}";
    }
    try {
      await launchUrlString(naviteUrl, mode: LaunchMode.externalApplication);
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("无法打开APP，将使用浏览器打开");
      await launchUrlString(webUrl, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> resetRoom(Site site, String roomId) async {
    if (this.site == site && this.roomId == roomId) {
      return;
    }

    _playUrlLookupToken += 1;
    _cancelDouyuPlaybackRefresh();
    _cancelPlaybackRecovery();
    final generation = ++_streamOperationGeneration;
    _streamLoadGeneration = generation;
    _cancelPlaybackStabilityCheck();
    _danmakuResumeTimer?.cancel();
    _danmakuResumeTimer = null;
    rxSite.value = site;
    rxRoomId.value = roomId;

    // 清除全部消息
    liveDanmaku.stop();
    messages.clear();
    superChats.clear();
    danmakuController?.clear();

    // 重新设置LiveDanmaku
    liveDanmaku = site.liveSite.getDanmaku();

    // 停止播放
    await player.stop();

    // 刷新信息
    if (_isStreamOperationCurrent(generation)) {
      await loadData();
    }
  }

  void copyErrorDetail() {
    Utils.copyToClipboard('''直播平台：${rxSite.value.name}
房间号：${rxRoomId.value}
错误信息：
${error?.toString()}
----------------
$_loadErrorStackTrace''');
    SmartDialog.showToast("已复制错误信息");
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    if (state == AppLifecycleState.paused) {
      _playUrlLookupToken += 1;
      _cancelDouyuPlaybackRefresh();
      Log.d("进入后台");
      //进入后台，关闭弹幕
      danmakuController?.clear();
      _resumeStreamPending = _resumeStreamPending ||
          _isChangingStream ||
          _playbackErrorTimer != null;
      _cancelPlaybackRecovery();
      isBackground = true;
      _streamOperationGeneration += 1;
      _cancelPlaybackStabilityCheck();
      _enterBackgroundTime = DateTime.now();
      _danmakuResumeTimer?.cancel();
      _danmakuResumeTimer = null;
      unawaited(liveDanmaku.stop());
    } else
    //返回前台
    if (state == AppLifecycleState.resumed) {
      Log.d("返回前台");
      isBackground = false;
      // canvas_danmaku 进入后台时会暂停内部渲染，返回前台后不会自动恢复。
      danmakuController?.resume();
      onPlayingChanged(player.state.playing);
      unawaited(_handleResumeFromBackground());
    }
  }

  /// 返回前台后重建弹幕连接。
  ///
  /// Android 从后台恢复时网络与 DNS 可能尚未就绪，因此延迟一次连接；
  /// 若期间再次进入后台，则取消本次恢复，避免后台持续重连。
  void _restartDanmakuAfterResume() {
    _danmakuResumeTimer?.cancel();
    if (!liveStatus.value || detail.value == null) {
      return;
    }

    _danmakuResumeTimer = Timer(const Duration(seconds: 1), () async {
      _danmakuResumeTimer = null;
      if (isBackground || !liveStatus.value || detail.value == null) {
        return;
      }

      try {
        await liveDanmaku.stop();
        if (isBackground) {
          return;
        }
        initDanmau();
        addSysMsg("正在重新连接弹幕服务器");
        await liveDanmaku.start(detail.value?.danmakuData);
      } catch (error) {
        Log.logPrint(error);
        onWSClose("弹幕服务器重连失败：$error");
      }
    });
  }

  /// 返回前台后处理直播流恢复。
  ///
  /// 后台连接可能被系统挂起或落后于实时进度，超过阈值时重新读取播放数据。
  /// 自动恢复已停止时，仅恢复弹幕，等待用户手动刷新播放。
  Future<void> _handleResumeFromBackground() async {
    final enterTime = _enterBackgroundTime;
    _enterBackgroundTime = null;

    if (_playbackRecoveryStopped) {
      _resumeStreamPending = false;
      _restartDanmakuAfterResume();
      return;
    }

    if (enterTime == null) {
      _restartDanmakuAfterResume();
      return;
    }

    final backgroundDuration = DateTime.now().difference(enterTime);
    if (!_resumeStreamPending &&
        (!liveStatus.value ||
            backgroundDuration < _backgroundReloadThreshold)) {
      _restartDanmakuAfterResume();
      return;
    }

    final operationGeneration = ++_streamOperationGeneration;
    _resumeStreamPending = false;
    Log.d("后台停留${backgroundDuration.inSeconds}秒，重新读取直播间和播放数据");
    await _reloadRoomAfterBackground(operationGeneration);
  }

  /// 重新读取直播间详情并重开播放器，用于刷新平台签名和追赶直播进度。
  Future<void> _reloadRoomAfterBackground(int operationGeneration) async {
    if (!_isStreamOperationCurrent(operationGeneration) ||
        _playbackRecoveryStopped) {
      return;
    }

    _backgroundReloadGeneration = operationGeneration;
    try {
      mediaErrorRetryCount = 0;
      await _refreshPlaybackData(operationGeneration, preserveLine: true);
    } catch (error) {
      if (_isStreamOperationCurrent(operationGeneration)) {
        Log.logPrint(error);
        addSysMsg("恢复直播失败：$error");
        await _stopPlaybackRecovery(operationGeneration,
            message: "恢复直播失败，请手动刷新");
      }
    } finally {
      if (_backgroundReloadGeneration == operationGeneration) {
        _backgroundReloadGeneration = null;
        if (_isStreamOperationCurrent(operationGeneration)) {
          _restartDanmakuAfterResume();
          _checkPendingPlaybackFailure(operationGeneration);
        }
      }
    }
  }

  // 用于启动开播时长计算和更新的函数
  void startLiveDurationTimer() {
    // 如果不是直播状态或者 showTime 为空，则不启动定时器
    if (!(detail.value?.status ?? false) || detail.value?.showTime == null) {
      liveDuration.value = "00:00:00"; // 未开播时显示 00:00:00
      _liveDurationTimer?.cancel();
      return;
    }

    try {
      int startTimeStamp = int.parse(detail.value!.showTime!);
      // 取消之前的定时器
      _liveDurationTimer?.cancel();
      // 创建新的定时器，每秒更新一次
      _liveDurationTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        int currentTimeStamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int durationInSeconds = currentTimeStamp - startTimeStamp;

        int hours = durationInSeconds ~/ 3600;
        int minutes = (durationInSeconds % 3600) ~/ 60;
        int seconds = durationInSeconds % 60;

        String formattedDuration =
            '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
        liveDuration.value = formattedDuration;
      });
    } catch (e) {
      liveDuration.value = "--:--:--"; // 错误时显示 --:--:--
    }
  }

  @override
  void onClose() {
    _playUrlLookupToken += 1;
    _cancelDouyuPlaybackRefresh();
    WidgetsBinding.instance.removeObserver(this);
    scrollController.removeListener(scrollListener);
    autoExitTimer?.cancel();

    _cancelPlaybackRecovery();
    _playlistSubscription?.cancel();
    _playlistSubscription = null;
    _streamOperationGeneration += 1;
    _backgroundReloadGeneration = null;
    _cancelPlaybackStabilityCheck();
    _danmakuResumeTimer?.cancel();
    _danmakuResumeTimer = null;
    liveDanmaku.stop();
    danmakuController = null;
    _liveDurationTimer?.cancel(); // 页面关闭时取消定时器
    super.onClose();
  }
}

class _DouyuPlaybackRefresh {
  _DouyuPlaybackRefresh({
    required this.roomId,
    required this.qualityName,
    required this.lookupToken,
    required this.revision,
  });

  final String roomId;
  final String qualityName;
  final int lookupToken;
  final int revision;
  bool cancelled = false;
  Timer? expiryTimer;
  Future<void>? ready;
  StreamIterator<LivePlayUrl>? updates;
  LiveRoomDetail? detail;
  List<LivePlayQuality>? qualities;
  int qualityIndex = 0;
  LivePlayUrl? playUrl;
}
