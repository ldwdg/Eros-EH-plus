import 'package:eros_fe/generated/l10n.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:eros_fe/common/controller/download/download_monitor.dart' as dm;
import 'package:eros_fe/common/controller/download/download_path_manager.dart';
import 'package:eros_fe/common/controller/download/download_task_manager.dart'
    as dtm;
import 'package:eros_fe/common/controller/download/gallery_slot_manager.dart';
import 'package:eros_fe/common/controller/download/image_download_processor.dart';
import 'package:eros_fe/common/controller/download/storage_adapter.dart';
import 'package:eros_fe/common/service/controller_tag_service.dart';
import 'package:eros_fe/common/service/ehsetting_service.dart';
import 'package:eros_fe/component/exception/error.dart';
import 'package:eros_fe/component/quene_task/quene_task.dart';
import 'package:eros_fe/index.dart';
import 'package:eros_fe/network/app_dio/pdio.dart';
import 'package:eros_fe/pages/gallery/controller/gallery_page_controller.dart';
import 'package:eros_fe/pages/tab/controller/download_view_controller.dart';
import 'package:eros_fe/store/db/entity/gallery_image_task.dart';
import 'package:eros_fe/store/db/entity/gallery_task.dart';
import 'package:executor/executor.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'cache_controller.dart';
import 'download_state.dart';

Future<String> get defDownloadPath async => GetPlatform.isAndroid
    ? await getAndroidDefaultDownloadPath()
    : (GetPlatform.isWindows
        ? path.join((await getDownloadsDirectory())!.path, 'fehviewer')
        : path.join(Global.appDocPath, 'Download'));

Future<String> getAndroidDefaultDownloadPath() async {
  final downloadPath = path.join(Global.extStorePath, 'Download');

  final dir = Directory(downloadPath);
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  return downloadPath;
}

// 使用dtm中定义的TaskStatus
typedef TaskStatus = dtm.TaskStatus;

class DownloadController extends GetxController {
  final DownloadState dState = DownloadState();

  final EhSettingService ehSettingService = Get.find();
  final CacheController cacheController = Get.find();

  // 新增的委托类实例
  late final DownloadPathManager pathManager;
  late final dtm.DownloadTaskManager taskManager;
  late final dm.DownloadMonitor downloadMonitor;
  late final ImageDownloadProcessor imageProcessor;
  late final StorageAdapter storageAdapter;
  late final GallerySlotManager gallerySlotManager;

  @override
  void onInit() {
    super.onInit();
    // logger.d(
    //     'DownloadController onInit multiDownload:${ehSettingService.multiDownload}');
    dState.executor = Executor(concurrency: ehSettingService.multiDownload);

    // 初始化委托类
    storageAdapter = StorageAdapter();
    pathManager = DownloadPathManager(ehSettingService);
    taskManager =
        dtm.DownloadTaskManager(dState, storageAdapter: storageAdapter);
    downloadMonitor = dm.DownloadMonitor(dState);
    imageProcessor = ImageDownloadProcessor(dState, cacheController);

    // 初始化画廊槽位管理器
    gallerySlotManager = GallerySlotManager(
      maxConcurrentGalleries: ehSettingService.concurrentGalleries,
      onStartGallery: _startGalleryDownload,
      onUpdateStatus: galleryTaskUpdateStatus,
    );

    asyncInit();
  }

  @override
  void onClose() {
    _cancelDownloadStateChkTimer();
    super.onClose();
  }

  Future<void> asyncInit() async {
    await pathManager.updateCustomDownloadPath();
    pathManager.allowMediaScan(ehSettingService.allowMediaScan);
    // 用完整的 initGalleryTasks，启动时同时恢复 running 与 enqueued 的任务；
    // 否则 enqueued（排队中）的任务启动后不会被重新调度，会卡在排队状态
    await initGalleryTasks();
  }

  Future<void> updateCustomDownloadPath() async {
    await pathManager.updateCustomDownloadPath();
    restoreGalleryTasks();
  }

  /// 切换允许媒体扫描
  Future<void> allowMediaScan(bool allow) async {
    await pathManager.allowMediaScan(allow);
  }

  /// 下载画廊
  Future<void> downloadGallery({
    required String url,
    required int fileCount,
    required String title,
    int? gid,
    String? token,
    String? coverUrl,
    double? rating,
    String? category,
    String? uploader,
    bool downloadOri = false,
    String? showKey,
  }) async {
    int gid0 = 0;
    String token0 = '';
    if (gid == null || token == null) {
      final RegExpMatch match =
          RegExp(r'/g/(\d+)/([0-9a-f]{10})/?').firstMatch(url)!;
      gid0 = int.parse(match.group(1)!);
      token0 = match.group(2)!;
    }

    // 先查询任务是否已存在
    final GalleryTask? oriTask =
        await isarHelper.findGalleryTaskByGidIsolate(gid ?? -1);
    if (oriTask != null) {
      showToast('Download task existed');
      logger.i('$gid 任务已存在');
      logger.d('${oriTask.toString()} ');
      return;
    }

    final String galleryDirName = path.join(
      '$gid - ${path.split(title).join('_').replaceAll(RegExp(r'[/:*"<>|,?]'), '_')}',
    );
    String dirPath;
    try {
      dirPath = await _getGalleryDownloadPath(dirName: galleryDirName);
    } catch (err, stack) {
      logger.e('创建目录失败', error: err, stackTrace: stack);
      showToast('create Directory error, $err');
      return;
    }

    logger.d('downloadPath:$dirPath');

    // 登记主任务表
    final GalleryTask galleryTask = GalleryTask(
      gid: gid ?? gid0,
      token: token ?? token0,
      url: url,
      title: title,
      fileCount: fileCount,
      dirPath: dirPath,
      status: TaskStatus.enqueued.value,
      addTime: DateTime.now().millisecondsSinceEpoch,
      coverUrl: coverUrl,
      rating: rating,
      category: category,
      uploader: uploader,
      downloadOrigImage: downloadOri,
      showKey: showKey,
    );

    logger.d('add NewTask ${galleryTask.toString()}');
    isarHelper.putGalleryTaskIsolate(galleryTask, replaceOnConflict: false);
    dState.galleryTaskMap[galleryTask.gid] = galleryTask;
    downloadViewAnimateListAdd();
    showToast('${galleryTask.gid} Download task start');

    // 使用_addGalleryTask添加到槽位管理器
    _addGalleryTask(
      galleryTask,
      groupCount: Get.find<GalleryPageController>(tag: pageCtrlTag)
          .gState
          .firstPageImage
          .length,
    );
  }

  void downloadViewAnimateListAdd() {
    if (Get.isRegistered<DownloadViewController>()) {
      Get.find<DownloadViewController>().animateGalleryListAddTask();
    }
  }

  /// 更新任务为已完成
  Future<GalleryTask?> galleryTaskComplete(int gid) async {
    logger.d('画廊任务完成: gid=$gid');
    dState.writeFailedTokens.remove(gid);
    final task = await taskManager.galleryTaskComplete(
      gid,
      cancelTimerCallback: _cancelDownloadStateChkTimer,
    );
    _updateDownloadView(['DownloadGalleryItem_$gid']);

    // 清理该画廊的所有重试计数
    imageProcessor.clearGalleryReDownloadCounts(gid);

    // 通知槽位管理器状态变化
    logger.d('通知槽位管理器画廊任务完成: gid=$gid');
    await gallerySlotManager.onGalleryStatusChanged(gid, TaskStatus.complete);
    logger.d('槽位管理器处理完成: gid=$gid');

    return task;
  }

  /// 暂停任务
  Future<GalleryTask?> galleryTaskPaused(int gid, {bool silent = false}) async {
    logger.d('画廊任务暂停: gid=$gid, silent=$silent');
    GalleryTask? task;
    try {
      task = await taskManager.galleryTaskPaused(
        gid,
        silent: silent,
        cancelTimerCallback: _cancelDownloadStateChkTimer,
      );
    } catch (e) {
      // 落库失败也要保持内存停止/错误提示，并仍然通知槽位
      logger.e('暂停落库失败: gid=$gid, type=${e.runtimeType}');
    }
    if (!silent) {
      _updateDownloadView(['DownloadGalleryItem_$gid']);
    }

    // 通知槽位管理器状态变化（成功 / 落库失败都只通知一次）
    try {
      logger.d('通知槽位管理器画廊任务暂停: gid=$gid');
      await gallerySlotManager.onGalleryStatusChanged(gid, TaskStatus.paused);
      logger.d('槽位管理器处理完成: gid=$gid');
    } catch (e) {
      logger.e('暂停后槽位通知失败: gid=$gid, type=${e.runtimeType}');
    }

    return task;
  }

  /// 恢复任务
  Future<void> galleryTaskResume(int gid) async {
    logger.d('画廊任务恢复: gid=$gid');
    // 明确的手动继续：解除限流全停闸门
    gallerySlotManager.setRateLimitStopped(false);
    // 明确的手动继续：清除写失败标记（自动恢复不会清）
    dState.writeFailedTokens.remove(gid);

    // 先标记为enqueued，确保槽位管理器能正确处理此任务
    await galleryTaskUpdateStatus(gid, TaskStatus.enqueued);

    // 恢复任务，addGalleryTask会将任务添加到槽位管理器
    await taskManager.galleryTaskResume(
      gid,
      addGalleryTaskCallback: _addGalleryTask,
    );

    // 注意：现在不再直接通知槽位管理器状态为running
    // 由槽位管理器自己管理状态变更，在合适的时候启动任务
    logger.d('恢复任务完成: gid=$gid');
  }

  /// 重下任务
  Future<void> galleryTaskRestart(int gid) async {
    loggerSimple.d('重启任务开始: gid=$gid');
    // 明确的手动重下：解除限流全停闸门 + 清除写失败标记
    gallerySlotManager.setRateLimitStopped(false);
    dState.writeFailedTokens.remove(gid);

    // 先尝试暂停正在进行的任务（如果有）
    // 这将取消现有下载和计时器
    if (dState.galleryTaskMap.containsKey(gid) &&
        dState.galleryTaskMap[gid]?.status == TaskStatus.running.value) {
      loggerSimple.d('先暂停当前运行中的任务: gid=$gid');
      await galleryTaskPaused(gid, silent: true);
    }

    // 取消特定任务的所有网络请求
    if (dState.cancelTokenMap.containsKey(gid) &&
        !(dState.cancelTokenMap[gid]?.isCancelled ?? true)) {
      loggerSimple.d('取消现有下载请求: gid=$gid');
      dState.cancelTokenMap[gid]?.cancel();
    }

    // 取消该任务的计时器
    _cancelDownloadStateChkTimer(gid);

    // 调用taskManager执行任务重启
    loggerSimple.d('执行任务重启: gid=$gid');
    await taskManager.galleryTaskRestart(
      gid,
      addGalleryTaskCallback: _addGalleryTask,
    );

    loggerSimple.d('重启任务完成: gid=$gid');
  }

  /// 更新任务进度
  GalleryTask? galleryTaskUpdate(
    int gid, {
    int? countComplete,
    String? coverImg,
  }) {
    return taskManager.galleryTaskUpdate(
      gid,
      countComplete: countComplete,
      coverImg: coverImg,
    );
  }

  /// 更新任务状态
  Future<GalleryTask?> galleryTaskUpdateStatus(
    int gid,
    TaskStatus status,
  ) async {
    logger.d('更新任务状态: gid=$gid, 新状态=$status (${status.value})');

    // 获取当前任务状态和信息用于记录
    GalleryTask? oldTask = dState.galleryTaskMap[gid];
    int? oldStatus = oldTask?.status;
    logger.d('当前任务: gid=$gid, 旧状态=$oldStatus, 任务=${oldTask?.title}');

    // 通过taskManager更新状态
    final task = await taskManager.galleryTaskUpdateStatus(gid, status);

    logger.d('状态更新完成: gid=$gid, 任务=${task?.title}, 新状态=${task?.status}');
    return task;
  }

  /// 根据gid获取任务
  Future<List<GalleryImageTask>> getImageTasks(int gid) async {
    final List<GalleryImageTask> tasks =
        await isarHelper.findImageTaskAllByGidIsolate(gid);
    return tasks;
  }

  /// 移除任务
  Future<void> removeDownloadGalleryTask({
    required int gid,
    bool shouldDeleteContent = true,
  }) async {
    // 清理该画廊的所有重试计数
    imageProcessor.clearGalleryReDownloadCounts(gid);

    await taskManager.removeDownloadGalleryTask(
      gid: gid,
      shouldDeleteContent: shouldDeleteContent,
    );
  }

  // 串行链：连续调用 resetConcurrency 时依次执行，不并发重置
  Future<void> _resetConcurrencyChain = Future<void>.value();

  Future<void> resetConcurrency({int? gid}) {
    final Future<void> next = _resetConcurrencyChain
        .then((_) => _resetConcurrencyImpl(gid: gid))
        .catchError((Object e) {
      logger.e('resetConcurrency 失败: ${e.runtimeType}');
    });
    _resetConcurrencyChain = next;
    return next;
  }

  Future<void> _resetConcurrencyImpl({int? gid}) async {
    loggerSimple.d('重置并发设置开始: gid=$gid');

    // 记录当前正在运行的任务GID列表，用于后续恢复
    final List<int> runningTaskGids = gid != null
        ? [gid]
        : dState.galleryTasks
            .where((task) => task.status == TaskStatus.running.value)
            .map((task) => task.gid)
            .toList();
    loggerSimple.d('当前运行中的任务: $runningTaskGids');

    // 重置UI状态，将所有运行中的任务临时标记为入队状态
    for (final gid in runningTaskGids) {
      if (dState.galleryTaskMap.containsKey(gid)) {
        GalleryTask? oldTask = dState.galleryTaskMap[gid];
        dState.galleryTaskMap[gid] =
            oldTask!.copyWith(status: TaskStatus.enqueued.value);
        _updateDownloadView(['DownloadGalleryItem_$gid']);
      }
    }

    // 取消网络请求
    if (gid != null) {
      final ct = dState.cancelTokenMap[gid];
      if (ct != null && !ct.isCancelled) {
        ct.cancel();
      }
      dState.cancelTokenMap.remove(gid);
    } else {
      // 取消所有网络请求（用于全局并发设置变更）
      for (final ct in dState.cancelTokenMap.values) {
        if (!ct.isCancelled) {
          ct.cancel();
        }
      }
      dState.cancelTokenMap.clear();
    }

    // 取消所有计时器
    _cancelDownloadStateChkTimer();

    // 关闭旧的executor以释放资源
    loggerSimple.d('关闭旧的executor');
    try {
      dState.executor.close();
      loggerSimple.d('旧的executor已关闭');
    } catch (e) {
      loggerSimple.e('关闭executor出错: $e');
    }

    // 创建新的executor
    loggerSimple.d('创建新的executor，并发数: ${ehSettingService.multiDownload}');
    dState.executor = Executor(concurrency: ehSettingService.multiDownload);

    // 先清空当前槽位状态和队列（旧轮），再设置并发数：
    // 避免扩容时 setMaxConcurrentGalleries 立刻启动旧候补
    gallerySlotManager.resetState();

    // 设置槽位管理器的并发数
    loggerSimple.d('设置槽位管理器的并发数: ${ehSettingService.concurrentGalleries}');
    await gallerySlotManager
        .setMaxConcurrentGalleries(ehSettingService.concurrentGalleries);

    // 清除下载缓存信息，确保重新开始不受旧状态影响
    dState.curComplete.clear();
    dState.lastCounts.clear();
    dState.receivedBytes.clear();
    dState.downloadCounts.clear();
    dState.noSpeed.clear();
    dState.downloadSpeeds.clear();
    dState.preComplete.clear();
    dState.reDownloadCounts.clear(); // 清理所有重试计数
    dState.imageSourceIds.clear();
    dState.quickRestartCounts.clear();

    // 保存数据库中的状态更改
    for (final gid in runningTaskGids) {
      if (dState.galleryTaskMap.containsKey(gid)) {
        await isarHelper.putGalleryTaskIsolate(dState.galleryTaskMap[gid]!);
      }
    }

    // 重新初始化所有任务
    loggerSimple.d('重新初始化所有任务');
    await initGalleryTasks();

    loggerSimple.d('重置并发设置完成');
  }

  void _addAllImages(int gid, List<GalleryImage> galleryImages) {
    for (final GalleryImage image in galleryImages) {
      final int? index = dState.downloadMap[gid]
          ?.indexWhere((GalleryImage e) => e.ser == image.ser);
      if (index != null && index != -1) {
        dState.downloadMap[gid]?[index] = image;
      } else {
        dState.downloadMap[gid]?.add(image);
      }
    }
  }

  // 添加任务队列
  void _addGalleryTask(
    GalleryTask galleryTask, {
    int? groupCount,
    List<GalleryImage>? images,
  }) {
    logger.d('添加画廊任务: gid=${galleryTask.gid}, 标题=${galleryTask.title}');
    dState.taskCancelTokens[galleryTask.gid] = TaskCancelToken();
    // D2：入队时就确定本轮轮次号并建好 CancelToken（排队中被暂停也能取消）
    dState.roundSeq[galleryTask.gid] = (dState.roundSeq[galleryTask.gid] ?? 0) + 1;
    dState.cancelTokenMap[galleryTask.gid] = CancelToken();
    final showKey = galleryTask.showKey;
    if (showKey != null) {
      _updateShowKey(galleryTask.gid, showKey);
    }

    // 使用槽位管理器添加任务，保存 groupCount 和 images 信息
    dState.galleryTaskExtraInfo[galleryTask.gid] = {
      'groupCount': groupCount,
      'images': images,
    };
    loggerSimple.d('将任务交给槽位管理器: gid=${galleryTask.gid}');
    gallerySlotManager.addGalleryTask(galleryTask);
    loggerSimple.d('槽位管理器处理完成: gid=${galleryTask.gid}');
  }

  // 启动画廊下载
  void _startGalleryDownload(GalleryTask galleryTask) {
    loggerSimple.d('槽位管理器请求启动画廊下载: gid=${galleryTask.gid}');
    final extraInfo = dState.galleryTaskExtraInfo[galleryTask.gid];
    final int? groupCount = extraInfo?['groupCount'] as int?;
    final List<GalleryImage>? images =
        extraInfo?['images'] as List<GalleryImage>?;

    loggerSimple.d(
        '准备添加任务到队列: gid=${galleryTask.gid}, fileCount=${galleryTask.fileCount}, groupCount=$groupCount}');
    // 捕获入队时的轮次 token：出队时若已被新轮替换/取消则不得启动
    final CancelToken? tokenAtEnqueue = dState.cancelTokenMap[galleryTask.gid];
    dState.queueTask.add(
      ({name}) {
        if (!identical(dState.cancelTokenMap[galleryTask.gid], tokenAtEnqueue)) {
          logger.d('队列里的旧轮次，跳过: gid=${galleryTask.gid}');
          return;
        }
        if (tokenAtEnqueue?.isCancelled ?? true) {
          logger.d('队列任务已取消，跳过: gid=${galleryTask.gid}');
          return;
        }
        logger.d('队列执行任务: $name, gid=${galleryTask.gid}');
        _startImageTask(
          galleryTask: galleryTask,
          groupCount: groupCount,
          images: images,
        );
        logger.d('_startImageTask执行完成: gid=${galleryTask.gid}');
      },
      taskName: '${galleryTask.gid}',
    );
    logger.d('任务已添加到队列: gid=${galleryTask.gid}');
  }

  // 取消下载任务定时器
  void _cancelDownloadStateChkTimer([int? gid]) {
    downloadMonitor.cancelDownloadStateChkTimer(gid: gid);
  }

  Future<void> checkSafPath(
      {String? uri, bool saveDownloadPath = false}) async {
    await pathManager.checkSafPath(
        uri: uri, saveDownloadPath: saveDownloadPath);
  }

  /// 获取下载路径
  Future<String> _getGalleryDownloadPath({String dirName = ''}) async {
    return pathManager.getGalleryDownloadPath(dirName: dirName);
  }

  GalleryImage? _getImageObj(int gid, int ser) {
    logger.d('获取图片对象: gid=$gid, ser=$ser');
    logger.t(
        'downloadMap: ${dState.downloadMap[gid]?.map((e) => e.ser).join(',')}');
    return dState.downloadMap[gid]
        ?.firstWhereOrNull((element) => element.ser == ser);
  }

  int _initDownloadMapByGid(int gid, {List<GalleryImage>? images}) {
    dState.downloadMap[gid] = images ?? [];
    return dState.downloadMap[gid]?.length ?? 0;
  }

  // 根据gid初始化下载任务计时器
  void _initDownloadStateChkTimer(int gid) {
    logger.d('初始化下载计时器: gid=$gid');

    // 直接提供回调函数，取代download_monitor内部默认实现
    // 这样可以避免重复调用checkDownloadStall和updateDownloadSpeed
    downloadMonitor.initDownloadStateChkTimer(
      gid,
      onTimerCallback: (int gid, Timer timer) {
        final task = dState.galleryTaskMap[gid];
        if (task != null && task.fileCount == task.completCount) {
          galleryTaskComplete(gid);
          return;
        }

        if (dState.galleryTaskMap[gid]?.status == TaskStatus.running.value) {
          // 更新下载速度显示
          downloadMonitor.updateDownloadSpeed(
            gid,
            maxCount: kMaxCount,
            periodSeconds: kPeriodSeconds,
          );

          // 检查下载停滞状态
          downloadMonitor.checkDownloadStall(
            gid,
            checkMaxCount: kCheckMaxCount,
            periodSeconds: kPeriodSeconds,
            onRetryNeededCallback: (int gid) {
              // 调度时捕获轮次 token（已排队旧回调要复核归属）
              final CancelToken? roundToken = dState.cancelTokenMap[gid];
              if (roundToken == null ||
                  identical(dState.writeFailedTokens[gid], roundToken)) {
                return; // 本轮写入失败：禁止停滞自动恢复
              }
              logger.d('检测到下载停滞，正在重试 gid:$gid, 时间:${DateTime.now()}');

              // 执行重试：暂停前 / 恢复前 / 异步重新入队前都复核轮次
              Future<void>(() async {
                try {
                  if (!identical(dState.cancelTokenMap[gid], roundToken)) {
                    return;
                  }
                  await galleryTaskPaused(gid, silent: true);
                  await Future<void>.delayed(
                      const Duration(microseconds: 1000));
                  if (!identical(dState.cancelTokenMap[gid], roundToken)) {
                    return;
                  }
                  if (identical(dState.writeFailedTokens[gid], roundToken)) {
                    return;
                  }
                  await galleryTaskResume(gid);
                } catch (e) {
                  logger.e('停滞自动恢复失败: gid=$gid, type=${e.runtimeType}');
                }
              });
            },
          );

          // 更新UI
          _updateDownloadView(['DownloadGalleryItem_$gid']);
        }
      },
    );
  }

  // 初始化任务列表
  Future<void> initGalleryTasks() async {
    loggerSimple.d('开始初始化任务列表');

    await taskManager.initGalleryTasks(
      addGalleryTaskCallback: _addGalleryTask,
      downloadTaskMigrationCallback: downloadTaskMigration,
    );

    // 额外处理：找出所有应该继续的任务（已入队或运行中）
    final List<GalleryTask> tasksToResume = dState.galleryTasks
        .where((task) =>
            task.status == TaskStatus.enqueued.value ||
            task.status == TaskStatus.running.value)
        .toList();

    loggerSimple.d('找到需要继续的任务: ${tasksToResume.length}个');

    // 确保槽位管理器有这些任务的记录
    for (final task in tasksToResume) {
      loggerSimple.d('检查任务: gid=${task.gid}, 状态=${task.status}');
      if (!gallerySlotManager.isGalleryActive(task.gid) &&
          !gallerySlotManager.isGalleryWaiting(task.gid)) {
        loggerSimple.d('重新添加任务到槽位管理器: gid=${task.gid}');
        _addGalleryTask(task);
      } else {
        loggerSimple.d('任务已在槽位管理器中: gid=${task.gid}');
      }
    }

    loggerSimple.d('任务初始化完成');
  }

  Future<void> downloadTaskMigration() async {
    final isMigrationed = hiveHelper.getDownloadTaskMigration();
    logger.t('downloadTaskMigration $isMigrationed');
    if (!isMigrationed) {
      logger.d('start download task Migration');
      await restoreGalleryTasks();
      hiveHelper.setDownloadTaskMigration(true);
    }
  }

  Future<void> restoreGalleryTasks({bool init = false}) async {
    await taskManager.restoreGalleryTasks(
      init: init,
      getDownloadPathCallback: _getGalleryDownloadPath,
      restoreTasksWithPathCallback: restoreGalleryTasksWithPath,
      restoreTasksWithSAFCallback: restoreGalleryTasksWithSAF,
      onInitCallback: onInit,
      resetDownloadViewAnimationKeyCallback: resetDownloadViewAnimationKey,
    );
  }

  Future<void> restoreGalleryTasksWithSAF(String currentDownloadPath) async {
    await storageAdapter.restoreGalleryTasksWithSAF(
      currentDownloadPath,
      _loadInfoFile,
    );
  }

  // 从当前下载目录恢复下载列表数据
  Future<void> restoreGalleryTasksWithPath(String currentDownloadPath) async {
    await storageAdapter.restoreGalleryTasksWithPath(
      currentDownloadPath,
      _loadInfoFile,
    );
  }

  Future<void> _loadInfoFile(File infoFile, String dirPath) async {
    await storageAdapter.loadInfoFile(infoFile, dirPath);
  }

  Future<void> rebuildGalleryTasks() async {
    final tasks = await isarHelper.findAllGalleryTasksIsolate();

    for (final task in tasks) {
      if (task.coverImage == null) {
        await isarHelper.updateGalleryTaskCover(task.gid);
      }
      storageAdapter.writeTaskInfoFile(task);
    }
  }

  void _updateShowKey(
    int gid,
    String showKey, {
    bool updateDB = false,
  }) {
    logger.t('update showKey $gid $showKey');
    dState.showKeyMap[gid] = showKey;
    if (!(dState.showKeyCompleteMap[gid]?.isCompleted ?? false)) {
      dState.showKeyCompleteMap[gid]?.complete(true);
    }
    if (updateDB) {
      // 如果直接操作数据库更新，不更新 map 数据，会导致后续状态更新时，直接将 map 中的 task 写入数据库，导致 showKey 丢失
      // 所以这里需要更新 map 数据 ， 数据库的更新由后续状态更新时，自动更新
      // TODO(3003n): 优化状态更新时，任务表的更新逻辑
      final task = dState.galleryTaskMap[gid];
      if (task != null) {
        dState.galleryTaskMap[gid] = task.copyWith(showKey: showKey);
      }
    }
  }

  /// 开始下载
  Future<void> _startImageTask({
    required GalleryTask galleryTask,
    int? groupCount,
    List<GalleryImage>? images,
  }) async {
    logger.d(
        '开始下载任务: gid=${galleryTask.gid}, 标题=${galleryTask.title}, 状态=${galleryTask.status}');

    // 如果完成数等于文件数 那么更新状态为完成
    if (galleryTask.completCount == galleryTask.fileCount) {
      logger.d(
          '任务已完成: gid=${galleryTask.gid}, 完成数=${galleryTask.completCount}/${galleryTask.fileCount}');
      await galleryTaskComplete(galleryTask.gid);
      _updateDownloadView(['DownloadGalleryItem_${galleryTask.gid}']);
      return;
    }

    // 初始化下载计时控制
    // logger.d('初始化下载计时器: gid=${galleryTask.gid}');
    _initDownloadStateChkTimer(galleryTask.gid);

    final List<GalleryImageTask> imageTasksOri =
        await isarHelper.findImageTaskAllByGidIsolate(galleryTask.gid);
    logger.d('获取已有图片任务: gid=${galleryTask.gid}, 任务数=${imageTasksOri.length}');

    final completeCount = imageTasksOri
        .where((element) => element.status == TaskStatus.complete.value)
        .length;
    logger.d(
        '已完成图片数: gid=${galleryTask.gid}, 完成数=$completeCount/${imageTasksOri.length}');

    // 初始化内存完成计数器（续传时以此为基准，之后每张图完成 +1）
    dState.curComplete[galleryTask.gid] = completeCount;

    // 同步内存中的 completCount，避免计时器/完成判断用到过期值
    final GalleryTask? existingTask = dState.galleryTaskMap[galleryTask.gid];
    if (existingTask != null) {
      dState.galleryTaskMap[galleryTask.gid] =
          existingTask.copyWith(completCount: completeCount);
    }

    // 重新统计后发现已全部完成（例如崩溃/断电重启后最后一张其实已下完，
    // 或状态被恢复逻辑置回 enqueued），直接置为完成，避免卡在排队/下载中状态
    if (completeCount == galleryTask.fileCount) {
      logger.d(
          '重数后确认全部完成: gid=${galleryTask.gid}, $completeCount/${galleryTask.fileCount}');
      await galleryTaskComplete(galleryTask.gid);
      _updateDownloadView(['DownloadGalleryItem_${galleryTask.gid}']);
      return;
    }

    await isarHelper.putGalleryTaskIsolate(
        galleryTask.copyWith(completCount: completeCount));

    // 初始化下载Map
    final initCount = _initDownloadMapByGid(galleryTask.gid, images: images);
    logger.d('初始化下载Map: gid=${galleryTask.gid}, 初始数量=$initCount');

    final putCount = await _updateImageTasksByGid(galleryTask.gid);
    logger.d('更新图片任务到数据库: gid=${galleryTask.gid}, 更新数量=$putCount');

    logger.d('更新任务状态为running: gid=${galleryTask.gid}');
    await galleryTaskUpdateStatus(galleryTask.gid, TaskStatus.running);

    _clearErrInfo(galleryTask.gid, updateView: false);

    // D2：入队时 _addGalleryTask 已建好本轮 CancelToken；没有时才兜底新建
    final CancelToken cancelToken =
        dState.cancelTokenMap[galleryTask.gid] ?? CancelToken();
    dState.cancelTokenMap[galleryTask.gid] = cancelToken;
    // 取消时唤醒 showKey 等待（否则要等满 30s 超时）
    cancelToken.whenCancel.then((_) {
      if (!identical(dState.cancelTokenMap[galleryTask.gid], cancelToken)) {
        return; // 旧轮的取消回调不能唤醒新轮的等待
      }
      final Completer? showKeyCompleter = dState.showKeyCompleteMap[galleryTask.gid];
      if (showKeyCompleter != null && !showKeyCompleter.isCompleted) {
        showKeyCompleter.complete(false);
      }
    });

    final realDirPath = galleryTask.realDirPath;
    if (realDirPath == null) {
      logger.e('下载路径为空: gid=${galleryTask.gid}');
      return;
    }

    final String downloadParentPath = realDirPath;
    logger.d('下载父目录: gid=${galleryTask.gid}, path=$downloadParentPath');

    final List<int> completeSerList = imageTasksOri
        .where((element) => element.status == TaskStatus.complete.value)
        .map((e) => e.ser)
        .toList();

    final int maxCompleteSer =
        completeSerList.isNotEmpty ? completeSerList.reduce(max) : 0;
    logger.d('最大已完成序号: gid=${galleryTask.gid}, maxCompleteSer=$maxCompleteSer');

    // 信号量并发控制（FIFO；释放时若有等待者，把许可直接移交队首，占用数不变）
    int activeDownload = 0;
    final List<Completer<bool>> downloadWaiters = <Completer<bool>>[];

    void releaseSlot() {
      while (downloadWaiters.isNotEmpty) {
        final Completer<bool> waiter = downloadWaiters.removeAt(0);
        if (!waiter.isCompleted) {
          waiter.complete(true); // 直接移交：activeDownload 不变
          return;
        }
      }
      if (activeDownload > 0) {
        activeDownload--;
      } else {
        assert(false, 'releaseSlot called more times than acquireSlot');
      }
    }

    Future<bool> acquireSlot() async {
      if (cancelToken.isCancelled) {
        return false;
      }
      if (activeDownload < ehSettingService.multiDownload) {
        activeDownload++;
        return true;
      }
      final Completer<bool> completer = Completer<bool>();
      downloadWaiters.add(completer);
      final bool granted = await completer.future;
      if (!granted) {
        return false; // 取消唤醒
      }
      // 许可已由 releaseSlot 直接移交（activeDownload 不变）；若交接后已取消 → 归还
      if (cancelToken.isCancelled) {
        releaseSlot();
        return false;
      }
      return true;
    }

    void cancelSlotWaiters() {
      for (final Completer<bool> waiter in downloadWaiters) {
        if (!waiter.isCompleted) {
          waiter.complete(false);
        }
      }
      downloadWaiters.clear();
    }

    cancelToken.whenCancel.then((_) => cancelSlotWaiters());

    // 循环进行下载图片
    logger.d('开始循环下载: gid=${galleryTask.gid}, 文件总数=${galleryTask.fileCount}');
    bool hasScheduledImage = false;
    bool waitForShowKey = true;
    // 首页数量每轮最多查询一次（0 或失败就停本轮，不能每个缺页都再查）
    bool firstPageCountQueried = false;
    // 本轮还没结束的图片任务数，初始 1 是调度循环自身的占位，循环结束时释放。
    // 归零时说明本轮全部结束，如果还有没下完的图片就尽快补下
    int pendingInRun = 1;
    void releasePending() {
      pendingInRun--;
      assert(pendingInRun >= 0, 'pendingInRun 重复释放');
      if (pendingInRun == 0) {
        _onImageRunDrained(galleryTask.gid, cancelToken);
      }
    }

    try {
    for (int index = 0; index < galleryTask.fileCount; index++) {
      final itemSer = index + 1;

      final oriImageTask =
          imageTasksOri.firstWhereOrNull((element) => element.ser == itemSer);
      if (oriImageTask?.status == TaskStatus.complete.value) {
        logger.t('图片已完成，跳过: gid=${galleryTask.gid}, ser=$itemSer');
        continue;
      }

      logger.t(
          '准备下载图片: gid=${galleryTask.gid}, ser=$itemSer/${galleryTask.fileCount}');

      if (groupCount == null || groupCount < 1) {
        if (firstPageCountQueried) {
          logger.e('首页图片数量仍为 0，停止本轮: gid=${galleryTask.gid}');
          return;
        }
        firstPageCountQueried = true;
        logger.d('获取首页图片数量: gid=${galleryTask.gid}, url=${galleryTask.url}');
        try {
          groupCount = await imageProcessor.fetchFirstPageCount(
            galleryTask.url!,
            cancelToken: cancelToken,
          );
        } catch (e) {
          if (cancelToken.isCancelled ||
              e is CancelException ||
              (e is DioException && CancelToken.isCancel(e))) {
            logger.t('获取首页数量时取消: gid=${galleryTask.gid}');
            return;
          }
          if ((e is EhError && e.type == EhErrorType.image509) ||
              e is Image509Exception) {
            _updateErrInfo(galleryTask.gid, '509');
            unawaited(_pauseAllForRateLimit(is509: true));
            return;
          }
          if (e is BadRequestException && e.code == 429) {
            _updateErrInfo(galleryTask.gid, '429');
            unawaited(_pauseAllForRateLimit(is509: false));
            return;
          }
          logger.e('获取首页图片数量失败: gid=${galleryTask.gid}, type=${e.runtimeType}');
          return;
        }
        logger.d('获取首页图片数量结果: gid=${galleryTask.gid}, fileCount=$groupCount');
        if (groupCount < 1) {
          logger.e('首页返回 0 张，停止本轮: gid=${galleryTask.gid}');
          _updateErrInfo(
              galleryTask.gid, L10n.current.download_missing_count(groupCount));
          return;
        }
      }

      final showKey = dState.showKeyMap[galleryTask.gid];

      // 只有本轮已经调度过图片任务时，才有可能拿到 showKey；否则（例如前面的图片
      // 都已完成被跳过）等待永远不会结束，任务会一直卡在 0 速度。
      // showKey 为空时 fetchImageInfoByApi 会退回解析 html，所以超时后直接继续即可。
      if (index > 0 && showKey == null && hasScheduledImage && waitForShowKey) {
        logger.d('等待showKey: gid=${galleryTask.gid}, index=$index');
        dState.showKeyCompleteMap[galleryTask.gid] = Completer<bool>.sync();
        final gotShowKey = await dState
            .showKeyCompleteMap[galleryTask.gid]?.future
            .timeout(kShowKeyWaitTimeout, onTimeout: () => false);
        if (gotShowKey != true) {
          logger.w('等待showKey超时，不再等待: gid=${galleryTask.gid}, index=$index');
          waitForShowKey = false;
        }
        logger.d(
            '继续执行，当前showKey: gid=${galleryTask.gid}, showKey=${dState.showKeyMap[galleryTask.gid] ?? 'null（自足获取）'}');
      } else if (index > 0 && showKey == null) {
        // 已经等待过一次，后续图片不再等待，直接交由任务内部自足获取
        logger.t('已等待过 showKey，跳过等待: gid=${galleryTask.gid}, index=$index');
      }

      // 等待期间任务可能已被暂停/重试，旧的循环不应再继续调度
      if (cancelToken.isCancelled) {
        logger.d('任务已取消，停止调度: gid=${galleryTask.gid}, index=$index');
        return;
      }

      hasScheduledImage = true;
      pendingInRun++;
      // 新并发控制：不再使用 executor.scheduleTask，而是直接启动异步任务
      unawaited(_processImageTask(
        galleryTask: galleryTask,
        itemSer: itemSer,
        oriImageTask: oriImageTask,
        cancelToken: cancelToken,
        groupCount: groupCount!,
        downloadParentPath: downloadParentPath,
        maxCompleteSer: maxCompleteSer,
        acquireSlot: acquireSlot,
        releaseSlot: releaseSlot,
      ).whenComplete(releasePending));
      }
    } catch (e, stack) {
      logger.e('下载调度循环异常: gid=${galleryTask.gid}, $e\n$stack');
    } finally {
      // 释放循环自身的占位（1）。逐图的 whenComplete(releasePending) 保留；
      // 只有 pendingInRun 归零（本轮全部结束）才会走到 _onImageRunDrained。
      logger.d('所有图片任务已加入队列: gid=${galleryTask.gid}');
      releasePending();
    }
  }

  bool _isNodeConnectionError(Object e) {
    if (e is DioException) {
      switch (e.type) {
        case DioExceptionType.connectionError:
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.receiveTimeout:
          return true;
        default:
          final inner = e.error;
          return inner is SocketException ||
              inner is TlsException ||
              inner is TimeoutException;
      }
    }
    return e is SocketException || e is TlsException || e is TimeoutException;
  }

  /// 本轮图片任务全部结束后调用：如果还有图片没下完，稍等片刻后重新开始本画廊，
  /// 把失败的图片补下，而不是等停滞检测（约 40 秒无速度）兜底
  void _onImageRunDrained(int gid, CancelToken cancelToken) {
    if (identical(dState.writeFailedTokens[gid], cancelToken)) {
      // 本轮写入失败：不补下；由唯一收尾方统一暂停（落库 paused + 通知槽位）
      unawaited(_finalizeWriteFailedRound(gid, cancelToken));
      return;
    }
    if (cancelToken.isCancelled) {
      return;
    }
    // 完成回调是异步写库的，稍等一下再判断是否真的有缺页
    Future<void>.delayed(kQuickRestartDelay, () async {
      if (cancelToken.isCancelled) {
        return;
      }
      final task = dState.galleryTaskMap[gid];
      if (!identical(dState.cancelTokenMap[gid], cancelToken)) {
        // 旧轮的收尾回调：该 gid 已绑定新的 token（重试/重启），不能唤醒新轮
        return;
      }
      if (task == null || task.status != TaskStatus.running.value) {
        return;
      }
      final missing = task.fileCount - (task.completCount ?? 0);
      if (missing <= 0) {
        return;
      }
      final restarted = dState.quickRestartCounts[gid] ?? 0;
      if (restarted >= kMaxQuickRestarts) {
        // 换源也下不了的图片（常见于这些图片只存在于当前网络连不上的节点上，
        // 换源只会在这几个节点之间来回切换），继续重试只会一直显示 0 速度。
        // 暂停任务并显示缺页数，让出下载槽位，用户可稍后手动继续
        logger.e('本轮结束仍缺 $missing 张，自动补下次数已用完，暂停任务: gid=$gid');
        await galleryTaskPaused(gid);
        _updateErrInfo(gid, L10n.current.download_missing_count(missing));
        return;
      }
      dState.quickRestartCounts[gid] = restarted + 1;
      logger.w(
          '本轮结束仍缺 $missing 张，立即补下(${restarted + 1}/$kMaxQuickRestarts): gid=$gid');
      await galleryTaskPaused(gid, silent: true);
      await galleryTaskResume(gid);
    });
  }

  /// 首图已无法产出 showKey（取图失败进入退避 / 完成但无 key）→ 结束等待，别让健康页等满 30s。
  void _endShowKeyWaitIfNoKey(int gid, CancelToken cancelToken) {
    if (!identical(dState.cancelTokenMap[gid], cancelToken)) {
      return; // 旧轮
    }
    if (dState.showKeyMap[gid] != null) {
      return; // 已拿到 key
    }
    final Completer? c = dState.showKeyCompleteMap[gid];
    if (c != null && !c.isCompleted) {
      c.complete(false);
    }
  }

  /// 下载完成后的写入（写库/SAF）失败：同步认领「本轮停止自动恢复」。
  /// 按 token 对象身份区分轮次：旧轮不得影响新轮。
  void _markWriteFailedRound(int gid, CancelToken cancelToken) {
    if (identical(dState.writeFailedTokens[gid], cancelToken)) {
      return; // 本轮首个失败已认领
    }
    dState.writeFailedTokens[gid] = cancelToken;
    logger.e('图片完成回写失败: gid=$gid, type=DownloadCompletionException');
    _updateErrInfo(gid, L10n.current.download_save_failed);
    _cancelDownloadStateChkTimer(gid); // 停监控
    if (!cancelToken.isCancelled) {
      cancelToken.cancel(); // 取消本轮并唤醒 showKey/取槽/退避等待
    }
  }

  /// 写失败轮次的唯一收尾方：落库 paused（silent:false）并通知槽位管理释放画廊槽。
  Future<void> _finalizeWriteFailedRound(int gid, CancelToken cancelToken) async {
    if (!identical(dState.cancelTokenMap[gid], cancelToken)) {
      return; // 旧轮
    }
    try {
      await galleryTaskPaused(gid, silent: false);
    } catch (e) {
      logger.e('写入失败后暂停异常: gid=$gid, type=${e.runtimeType}');
    }
  }

  /// 单张图片任务：每次「实际尝试」单独取槽（取图信息 + 传输 + 收尾），
  /// 退避在槽外（不占 activeTaskCounts），退避后重新排队取槽。
  Future<void> _processImageTask({
    required GalleryTask galleryTask,
    required int itemSer,
    required GalleryImageTask? oriImageTask,
    required CancelToken cancelToken,
    required int groupCount,
    required String downloadParentPath,
    required int maxCompleteSer,
    required Future<bool> Function() acquireSlot,
    required void Function() releaseSlot,
  }) async {
    logger.d('开始处理图片任务: gid=${galleryTask.gid}, ser=$itemSer');
    final int maxSer = galleryTask.fileCount + 1;
    final bool firstReDownload = itemSer > 1 && itemSer < maxCompleteSer + 2;

    for (int attempt = 0;; attempt++) {
      final bool gotSlot = await acquireSlot();
      if (!gotSlot) {
        logger.t('等待槽位时取消: gid=${galleryTask.gid}, ser=$itemSer');
        return;
      }
      Duration? retryDelay;
      try {
        if (cancelToken.isCancelled) {
          return;
        }
        dState.activeTaskCounts[galleryTask.gid] =
            (dState.activeTaskCounts[galleryTask.gid] ?? 0) + 1;
        try {
          final GalleryImage? preImage =
              await imageProcessor.checkAndGetImageList(
            galleryTask.gid,
            itemSer,
            galleryTask.fileCount,
            groupCount,
            galleryTask.url,
            cancelToken: cancelToken,
            addAllImagesCallback: _addAllImages,
            getImageObjCallback: _getImageObj,
          );

          if (preImage == null) {
            logger.e('获取图片信息失败: gid=${galleryTask.gid}, ser=$itemSer');
            _endShowKeyWaitIfNoKey(galleryTask.gid, cancelToken);
            return;
          }

          // await 之后再次校验：本轮可能已被取消/被新轮替换（D2 轮次隔离）
          if (cancelToken.isCancelled ||
              !identical(dState.cancelTokenMap[galleryTask.gid], cancelToken)) {
            logger.t('取图信息后本轮已取消/被替换，不进入下载: gid=${galleryTask.gid}, ser=$itemSer');
            return;
          }

          logger.t(
              '开始下载图片: gid=${galleryTask.gid}, ser=$itemSer, attempt=$attempt, imageUrl=${preImage.imageUrl}');
          await imageProcessor.downloadImageFlow(
            preImage,
            oriImageTask,
            galleryTask.gid,
            downloadParentPath,
            maxSer,
            showKey: dState.showKeyMap[galleryTask.gid],
            downloadOrigImage: galleryTask.downloadOrigImage ?? false,
            cancelToken: cancelToken,
            // 重试时强制重新解析图片地址，多次失败后会自动换源
            reDownload: attempt > 0 || firstReDownload,
            onDownloadCompleteWithFileName: (String fileName) =>
                _onDownloadComplete(
              fileName,
              galleryTask.gid,
              itemSer,
            ),
            putImageTaskCallback: _putImageTask,
          );
          logger.t('下载图片完成: gid=${galleryTask.gid}, ser=$itemSer');
          // 命中缓存/旧链接完成但没产出 showKey → 结束其它页的等待
          _endShowKeyWaitIfNoKey(galleryTask.gid, cancelToken);
          return;
        } finally {
          final int remaining =
              (dState.activeTaskCounts[galleryTask.gid] ?? 1) - 1;
          if (remaining <= 0) {
            dState.activeTaskCounts.remove(galleryTask.gid);
          } else {
            dState.activeTaskCounts[galleryTask.gid] = remaining;
          }
        }
      } catch (e) {
        if (cancelToken.isCancelled ||
            e is CancelException ||
            (e is DioException && CancelToken.isCancel(e))) {
          logger.t('下载图片取消: gid=${galleryTask.gid}, ser=$itemSer');
          return;
        }

        if (e is DownloadCompletionException) {
          // 已下载校验通过后的写库/SAF 失败：同步标记本轮停止自动恢复
          logger.e('图片完成回写失败: gid=${galleryTask.gid}, ser=$itemSer, type=DownloadCompletionException');
          _markWriteFailedRound(galleryTask.gid, cancelToken);
          return;
        }

        // 单次失败只记警告，重试次数用尽时才记错误
        logger.w(
            '下载图片失败: gid=${galleryTask.gid}, ser=$itemSer, attempt=$attempt, error=$e');

        if ((e is EhError && e.type == EhErrorType.image509) ||
            e is Image509Exception) {
          _updateErrInfo(galleryTask.gid, '509');
          unawaited(_pauseAllForRateLimit(is509: true));
          return; // 不向无人监听的 Future 重抛
        }

        if (e is BadRequestException && e.code == 429) {
          _updateErrInfo(galleryTask.gid, '429');
          unawaited(_pauseAllForRateLimit(is509: false));
          return;
        }

        if (attempt >= kMaxImageRetries) {
          logger.e(
              '图片重试次数用尽: gid=${galleryTask.gid}, ser=$itemSer, attempts=${attempt + 1}, error=$e');
          return;
        }

        // 图片节点连不上（握手失败、连接被重置、超时）时，等待没有意义，立即换源；
        // 其他错误按 2、4、8、16 秒退避
        final delay = _isNodeConnectionError(e)
            ? kNodeErrorRetryDelay
            : kImageRetryBaseDelay * (1 << attempt);
        logger.w(
            '${delay.inMilliseconds}ms 后重试: gid=${galleryTask.gid}, ser=$itemSer, attempt=${attempt + 1}/$kMaxImageRetries');
        // 首个取 key 的尝试已失败进入退避 → 不再等 showKey（其它页走 HTML 回退）
        _endShowKeyWaitIfNoKey(galleryTask.gid, cancelToken);
        retryDelay = delay;
      } finally {
        releaseSlot();
      }

      if (retryDelay == null) {
        return;
      }
      // 槽外退避：不占 activeTaskCounts；等待可被取消唤醒
      if (cancelToken.isCancelled) {
        return;
      }
      final Completer<void> wake = Completer<void>();
      final Timer timer = Timer(retryDelay, () {
        if (!wake.isCompleted) wake.complete();
      });
      cancelToken.whenCancel.then((_) {
        if (!wake.isCompleted) wake.complete();
      });
      await wake.future;
      timer.cancel();
      if (cancelToken.isCancelled) {
        return;
      }
    }
  }

  void _updateErrInfo(int gid, String error) {
    dState.errInfoMap[gid] = error;
    _updateDownloadView(['DownloadGalleryItem_$gid']);
  }

  void _clearErrInfo(int gid, {bool updateView = true}) {
    dState.errInfoMap.remove(gid);
    if (updateView) {
      _updateDownloadView(['DownloadGalleryItem_$gid']);
    }
  }

  // 下载完成回调
  Future _onDownloadComplete(String fileName, int gid, int itemSer) async {
    loggerSimple.d('画廊项目下载完成: gid=$gid, 序号=$itemSer, 文件=$fileName');

    // 下载完成 更新数据库明细（isolate 内标记完成；其返回的 findAll 计数
    // 因 mdbx 写事务快照固定而读到过期值，不可用于完成判断，仅用于取封面）
    final List<GalleryImageTask> listComplete = kDebugMode
        ? await isarHelper.onDownloadComplete(
            gid,
            itemSer,
            TaskStatus.complete.value,
          )
        : await isarHelper.onDownloadCompleteIsolate(
            gid,
            itemSer,
            TaskStatus.complete.value,
          );

    final coverImg =
        listComplete.firstWhereOrNull((element) => element.ser == 1)?.filePath;

    // 用内存单调计数器（每张图完成回调一次 +1），替代 isolate 里过期的 findAll 计数
    final int doneCount = (dState.curComplete[gid] ?? 0) + 1;
    dState.curComplete[gid] = doneCount;

    final GalleryTask? task = galleryTaskUpdate(
      gid,
      countComplete: doneCount,
      coverImg: coverImg,
    );

    if (task != null) {
      // 用计数器判断完成，await 确保状态落库
      if (doneCount >= task.fileCount) {
        await galleryTaskComplete(gid);
      }
    } else {
      logger.e('无法更新画廊任务: gid=$gid, 任务不存在');
    }
    _updateDownloadView(['DownloadGalleryItem_$gid']);
  }

  void _updateDownloadView([List<Object>? ids]) {
    if (Get.isRegistered<DownloadViewController>()) {
      Get.find<DownloadViewController>().update(ids);
    }
  }

  void resetDownloadViewAnimationKey() {
    if (Get.isRegistered<DownloadViewController>()) {
      Get.find<DownloadViewController>().animatedGalleryListKey =
          GlobalKey<AnimatedListState>();
    }
  }

  Future<void> _putImageTask(
    int gid,
    GalleryImage image,
    String? fileName,
    int? status,
  ) async {
    // final GalleryImageTask? oriImageTask =
    //     await isarHelper.findImageTaskAllByGidSerIsolate(gid, image.ser);
    final GalleryImageTask? oriImageTask =
        await isarHelper.findImageTaskAllByGidSer(gid, image.ser);

    final GalleryImageTask newImageTask = GalleryImageTask(
      gid: gid,
      token: image.token ?? '',
      href: image.href,
      ser: image.ser,
      imageUrl: image.imageUrl,
      sourceId: image.sourceId,
      filePath: fileName,
      status: status,
    );

    final GalleryImageTask imageTask = oriImageTask?.copyWith(
          token: image.token ?? '',
          href: image.href,
          imageUrl: image.imageUrl,
          sourceId: image.sourceId,
          filePath: fileName,
          status: status,
        ) ??
        newImageTask;

    logger.t(
        'putImageTask => statue:${imageTask.status} name:${imageTask.filePath}');

    if (kDebugMode) {
      await isarHelper.putImageTask(imageTask);
    } else {
      await isarHelper.putImageTaskIsolate(imageTask);
    }
  }

  Future<int> _updateImageTasksByGid(int gid,
      {List<GalleryImage>? images}) async {
    // 插入所有任务明细
    final List<GalleryImageTask>? galleryImageTasks =
        (images ?? dState.downloadMap[gid])
            ?.map((GalleryImage e) => GalleryImageTask(
                  gid: gid,
                  token: '',
                  href: e.href,
                  ser: e.ser,
                  imageUrl: e.imageUrl,
                  sourceId: e.sourceId,
                ))
            .toList();

    if (galleryImageTasks != null) {
      logger.d('插入所有任务明细 $gid ${galleryImageTasks.length}');
      await isarHelper.putAllImageTaskIsolate(galleryImageTasks);
    }

    return galleryImageTasks?.length ?? 0;
  }

  // 暂停所有任务

  Future<void>? _rateLimitPauseFuture;

  /// 站点限流（429/509）全停：首次命中同步取消全部在途 token 阻止自动恢复，
  /// 后续并发命中复用同一个暂停操作；全部 await 落 paused 后只提示一次。
  Future<void> _pauseAllForRateLimit({required bool is509}) {
    final Future<void>? existing = _rateLimitPauseFuture;
    if (existing != null) {
      return existing;
    }
    final Future<void> fut = _pauseAllForRateLimitImpl(is509: is509);
    _rateLimitPauseFuture = fut;
    return fut.whenComplete(() {
      if (identical(_rateLimitPauseFuture, fut)) {
        _rateLimitPauseFuture = null;
      }
    });
  }

  Future<void> _pauseAllForRateLimitImpl({required bool is509}) async {
    // 同步：先关上候补启动闸门（随后每个 pause 的通知也不会启动候补）
    gallerySlotManager.setRateLimitStopped(true);
    final List<GalleryTask> tasks = dState.galleryTasks
        .where((task) => task.status != TaskStatus.complete.value)
        .toList();
    // 同步：取消全部在途 token（阻止自动恢复 / 补下）
    for (final GalleryTask task in tasks) {
      final CancelToken? ct = dState.cancelTokenMap[task.gid];
      if (ct != null && !ct.isCancelled) {
        ct.cancel();
      }
    }
    await Future.wait(tasks.map((GalleryTask task) async {
      try {
        await galleryTaskPaused(task.gid);
      } catch (e) {
        // 个别落库失败：记录并保留停止状态
        logger.e('限流全停暂停失败: gid=${task.gid}, type=${e.runtimeType}');
      }
    }));
    if (is509) {
      show509Toast();
    } else {
      show429Toast();
    }
  }

  void _galleryTaskPausedAll() {
    for (final task in dState.galleryTasks) {
      if (task.status != TaskStatus.complete.value) {
        galleryTaskPaused(task.gid);
        _updateDownloadView(['DownloadGalleryItem_${task.gid}']);
      }
    }
  }

  /// 设置同时下载的画廊数
  void setConcurrentGalleries(int count) {
    logger
        .d('请求设置同时下载画廊数: $count, 当前值: ${ehSettingService.concurrentGalleries}');

    if (count > 0 && count <= 5) {
      final int oldValue = ehSettingService.concurrentGalleries;
      ehSettingService.concurrentGalleries = count;
      logger.d('设置同时下载画廊数成功: $oldValue -> $count');

      logger.d('更新槽位管理器最大并发数: $count');
      gallerySlotManager.setMaxConcurrentGalleries(count);
      logger.d(
          '槽位管理器更新完成, 当前活动画廊: ${gallerySlotManager.activeGalleriesCount}, 等待数: ${gallerySlotManager.waitingCount}');
    } else {
      logger.e('设置同时下载画廊数失败: 值超出范围(1-5): $count');
    }
  }

  /// 设置最大下载图片线程数
  Future<void> setMultiDownload(int count) async {
    loggerSimple
        .d('请求设置最大下载图片线程数: $count, 当前值: ${ehSettingService.multiDownload}');

    if (count > 0 && count <= 32) {
      final int oldValue = ehSettingService.multiDownload;
      ehSettingService.multiDownload = count;
      loggerSimple.d('设置最大下载图片线程数成功: $oldValue -> $count');

      // 重置并发设置，应用新的线程数
      await resetConcurrency();
    } else {
      logger.e('设置最大下载图片线程数失败: 值超出范围(1-32): $count');
    }
  }
}
