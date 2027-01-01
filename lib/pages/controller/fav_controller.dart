import 'package:eros_fe/common/controller/localfav_controller.dart';
import 'package:eros_fe/common/controller/user_controller.dart';
import 'package:eros_fe/common/global.dart';
import 'package:eros_fe/common/service/ehsetting_service.dart';
import 'package:eros_fe/common/service/theme_service.dart';
import 'package:eros_fe/const/theme_colors.dart';
import 'package:eros_fe/extension.dart';
import 'package:eros_fe/generated/l10n.dart';
import 'package:eros_fe/models/fav_add.dart';
import 'package:eros_fe/models/favcat.dart';
import 'package:eros_fe/models/gallery_provider.dart';
import 'package:eros_fe/network/favorite_mutation.dart';
import 'package:eros_fe/network/request.dart';
import 'package:eros_fe/pages/gallery/view/gallery_favcat.dart';
import 'package:eros_fe/pages/gallery/controller/gallery_page_controller.dart';
import 'package:eros_fe/pages/item/controller/galleryitem_controller.dart';
import 'package:eros_fe/utils/logger.dart';
import 'package:eros_fe/utils/toast.dart';
import 'package:flutter/cupertino.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';
import 'package:get/get.dart';

import 'favorite_sel_controller.dart';

class FavController extends GetxController {
  final EhSettingService _ehSettingService = Get.find();
  final LocalFavController _localFavController = Get.find();

  // 收藏输入框控制器
  final TextEditingController _favnoteController = TextEditingController();
  FixedExtentScrollController _fixedExtentScrollController =
      FixedExtentScrollController();

  final FavoriteSelectorController _favoriteSelectorController = Get.find();

  /// 收藏计数调整：本地计数按真实列表长度；网络计数只在服务端确认后增减。
  void _applyFavCounts(String newFavcat, String oriFavcat) {
    if (newFavcat == 'l') {
      // 本地收藏：不改网络分类计数；本地 = 列表长度
      _favoriteSelectorController.syncLocalCount();
      return;
    }
    if (oriFavcat.isNotEmpty && oriFavcat != 'l') {
      _favoriteSelectorController.decrease(oriFavcat);
    }
    _favoriteSelectorController.increase(newFavcat);
  }

  /// 本地收藏需要 GalleryProvider：优先列表项控制器；详情页可直接进入（无列表
  /// 控制器）时退回当前详情页的 provider。
  GalleryProvider? _localFavProviderForGid(String gid) {
    if (Get.isRegistered<GalleryItemController>(tag: gid)) {
      return Get.find<GalleryItemController>(tag: gid).galleryProvider;
    }
    if (Get.isRegistered<GalleryPageController>(tag: gid)) {
      return Get.find<GalleryPageController>(tag: gid).gState.galleryProvider;
    }
    return null;
  }

  Future<Favcat?> showFavListDialog(
    BuildContext context,
    List<Favcat> favList,
  ) async {
    return _ehSettingService.isFavPicker.value
        ? await _showAddFavPicker(context, favList)
        : await _showAddFavList(context, favList);
  }

  int _favPopupLoadSeq = 0;
  // 本次收藏弹窗的状态（不跨弹窗保留）
  bool _favPickerUserScrolled = false;
  bool _favPickerProgrammaticScroll = false;

  // 备注保护：本次弹窗预读状态 + 用户是否手动编辑过
  bool _favNoteKnown = false; // 已可靠读到 favNote（可能是空串）
  bool _favNoteEdited = false; // 用户在本弹窗手动输入过（含清空）
  String _favNoteLoaded = '';
  Future<FavAdd?>? _favInfoFuture;

  Future<FavAdd?> _getFavaddInfo(String gid, String token, int loadSeq) async {
    try {
      final favAdd = await galleryGetFavorite(gid, token);
      if (loadSeq != _favPopupLoadSeq) {
        // 弹窗已关闭/已开新弹窗：不再刷新控件；结果仍返回给已确认的提交读取
        return favAdd;
      }
      final String? favNote = favAdd.favNote;
      if (favNote != null) {
        // null = 缺失字段（未知）；空串 = 明确读到空备注。
        _favNoteKnown = true;
        _favNoteLoaded = favNote;
        if (!_favNoteEdited) {
          _favnoteController.text = favNote;
        }
      }
      final selectFav = favAdd.selectFavcat;
      // 按 favId 在「过滤掉 a」后的列表里定位（与 picker 的条目一致）
      final List<Favcat> _filtered = _favoriteSelectorController.favcatList
          .where((element) => element.favId != 'a')
          .toList();
      final int fav = _filtered
          .indexWhere((element) => element.favId == (selectFav ?? ''));
      // 用户已经手动滚动过 → 迟到的网络结果不能再移动滚轮
      if (_fixedExtentScrollController.hasClients &&
          fav >= 0 &&
          !_favPickerUserScrolled) {
        _favPickerProgrammaticScroll = true;
        try {
          await _fixedExtentScrollController.animateToItem(
            fav,
            duration: const Duration(milliseconds: 300),
            curve: Curves.ease,
          );
        } finally {
          _favPickerProgrammaticScroll = false;
        }
      }
      return favAdd;
    } catch (e) {
      logger.w('load favorite popup failed: $e');
      return null;
    }
  }

  /// 添加收藏 Picker 形式
  Future<Favcat?> _showAddFavPicker(
      BuildContext context, List<Favcat> favList) async {
    // 选项与取值必须用同一份「过滤掉 a」后的列表，不能用原 favList 的 index 取值
    final List<Favcat> _favPickerFavList =
        favList.where((value) => value.favId != 'a').toList();
    // 本次弹窗的初始索引 = 本次 scrollController 的 initialItem（由本次 oriFavcat 决定）。
    // 不能沿用上一次弹窗残留的状态。
    _favPickerUserScrolled = false;
    _favPickerProgrammaticScroll = false;
    final int _initialIndex = _fixedExtentScrollController.initialItem
        .clamp(0, _favPickerFavList.isEmpty ? 0 : _favPickerFavList.length - 1);
    int _favIndex = _initialIndex;

    final List<Widget> _favPickerList = List<Widget>.from(
        _favPickerFavList.map((Favcat e) => Row(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 4, bottom: 4),
                  child: FaIcon(FontAwesomeIcons.solidHeart,
                    color: ThemeColors.favColor[e.favId],
                    size: 18,
                  ),
                ),
                Text(e.favTitle),
              ],
            ))).toList();

    return showCupertinoDialog<Favcat>(
      context: context,
      barrierDismissible: true,
      builder: (BuildContext context) {
        return CupertinoAlertDialog(
          title: GestureDetector(
            onLongPress: () {
              _ehSettingService.isFavPicker.value = false;
              showToast('切换样式');
            },
            child: Text(L10n.of(context).add_to_favorites),
          ),
          content: Container(
            child: Column(
              children: <Widget>[
                Container(
                  height: 250,
                  child: CupertinoPicker(
                    scrollController: _fixedExtentScrollController,
                    itemExtent: 30,
                    onSelectedItemChanged: (int index) {
                      _favIndex = index;
                      if (!_favPickerProgrammaticScroll) {
                        _favPickerUserScrolled = true;
                      }
                    },
                    children: _favPickerList,
                  ),
                ),
                CupertinoTextField(
                  controller: _favnoteController,
                  onChanged: (_) => _favNoteEdited = true,
                  maxLines: null,
                  decoration: BoxDecoration(
                    color: ehTheme.favnoteTextFieldBackgroundColor,
                    borderRadius: const BorderRadius.all(Radius.circular(8.0)),
                  ),
                )
              ],
            ),
          ),
          actions: <Widget>[
            CupertinoDialogAction(
              child: Text(L10n.of(context).cancel),
              onPressed: () {
                Get.back();
              },
            ),
            CupertinoDialogAction(
              child: Text(L10n.of(context).ok),
              onPressed: () {
                // 从本次滚轮读取实际选中项；未挂载时回退到本次初始索引
                final int index = _fixedExtentScrollController.hasClients
                    ? _fixedExtentScrollController.selectedItem
                    : _favIndex;
                final int safeIndex =
                    (index >= 0 && index < _favPickerFavList.length)
                        ? index
                        : _initialIndex;
                Get.back(
                    result: _favPickerFavList[safeIndex]
                        .copyWith(note: _favnoteController.text.oN));
              },
            ),
          ],
        );
      },
    );
  }

  /// 添加收藏 List形式
  Future<Favcat?> _showAddFavList(
    BuildContext context,
    List<Favcat> favList,
  ) async {
    final List<Widget> _favcatList = List<Widget>.from(favList
        .where((value) => value.favId != 'a')
        .map((Favcat fav) => FavCatAddListItem(
              text: fav.favTitle,
              favcat: fav.favId,
              totNum: fav.totNum,
              onTap: () {
                // 返回数据
                Get.back(
                    result: fav.copyWith(note: _favnoteController.text.oN));
              },
            ))).toList();

    logger.t(_favcatList.length);

    return showCupertinoDialog<Favcat?>(
      barrierDismissible: true,
      context: context,
      builder: (BuildContext context) {
        return CupertinoAlertDialog(
          title: GestureDetector(
            onLongPress: () {
              _ehSettingService.isFavPicker.value = true;
              showToast('切换样式');
            },
            child: Text(L10n.of(context).add_to_favorites),
          ),
          content: Container(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                ..._favcatList,
                CupertinoTextField(
                  controller: _favnoteController,
                  onChanged: (_) => _favNoteEdited = true,
                  maxLines: null,
                  decoration: BoxDecoration(
                    color: ehTheme.favnoteTextFieldBackgroundColor,
                    borderRadius: const BorderRadius.all(Radius.circular(8.0)),
                  ),
                  placeholder: 'Favorites note',
                ).paddingOnly(top: 8.0),
              ],
            ),
          ),
          actions: <Widget>[
            CupertinoDialogAction(
              child: Text(L10n.of(context).cancel),
              onPressed: () {
                Get.back();
              },
            ),
          ],
        );
      },
    );
  }

  /// 点击收藏按钮处理
  Future<Favcat?> addFav(
    String gid,
    String token, {
    String oriFavcat = '',
    String oriFavnote = '',
  }) async {
    logger.d('bbb add fav $gid $token');
    final String? _lastFavcat = _ehSettingService.lastFavcat;

    _favnoteController.text = oriFavnote;

    // 添加到上次收藏夹
    if ((_ehSettingService.isFavLongTap.value) &&
        _lastFavcat != null &&
        _lastFavcat.isNotEmpty) {
      logger.t('添加到上次收藏夹');
      return addToLastFavcat(gid, token, _lastFavcat, oriFavcat: oriFavcat);
    } else {
      // 手选收藏夹
      logger.t('手选收藏夹');
      return await selectToSave(gid, token, oriFavcat: oriFavcat);
    }
  }

  // 选择并收藏
  Future<Favcat?> selectToSave(
    String gid,
    String token, {
    String oriFavcat = '',
    VoidCallback? startLoading,
  }) async {
    _favnoteController.clear();
    final BuildContext context = Get.context!;

    // 预读与提交之间校验账号：记录本次操作开始时的 memberId
    final String? _memberIdAtStart = Get.isRegistered<UserController>()
        ? Get.find<UserController>().user.value.memberId
        : null;

    final List<Favcat> favList = _favoriteSelectorController.favcatList;

    if (oriFavcat.isNotEmpty) {
      // 按 favId 定位（picker 列表已过滤掉 a，不能再用原始 index）
      final List<Favcat> _filtered =
          favList.where((element) => element.favId != 'a').toList();
      final int _oriFav =
          _filtered.indexWhere((element) => element.favId == oriFavcat);
      logger.d('_oriFav $_oriFav');
      _fixedExtentScrollController = FixedExtentScrollController(
          initialItem: _oriFav < 0 ? 0 : _oriFav);
    } else {
      _fixedExtentScrollController = FixedExtentScrollController();
    }

    // 异步获取原note信息等
    _favNoteKnown = false;
    _favNoteEdited = false;
    _favNoteLoaded = '';
    final loadSeq = ++_favPopupLoadSeq;
    _favInfoFuture = _getFavaddInfo(gid, token, loadSeq);

    // diaolog 获取选择结果
    Favcat? result;
    try {
      result = await showFavListDialog(context, favList);
    } catch (e, stack) {
      logger.e('$e\n$stack');
    } finally {
      _favPopupLoadSeq++;
    }

    logger.t('$result  ${result.runtimeType}');

    if (result != null) {
      startLoading?.call();
      logger.t('add fav $result');

      final String _favcat = result.favId;
      final String _favTitle = result.favTitle;

      // 预读与提交之间账号不能被切换（切换后不得写入旧账号的收藏）
      if (Get.isRegistered<UserController>() &&
          Get.find<UserController>().user.value.memberId != _memberIdAtStart) {
        showToast('账号已切换，收藏未提交');
        return null;
      }

      // 备注保护：只有「用户编辑过（含主动清空）」或「可靠读到旧备注」才允许提交。
      String? _favnote;
      if (_favcat == 'l') {
        _favnote = ''; // 本地分类：不用备注、不等待网络预读
      } else if (_favNoteEdited) {
        _favnote = result.note ?? '';
      } else if (_favNoteKnown) {
        _favnote = _favNoteLoaded;
      } else {
        // 未编辑且旧备注未知 → 等本次预读的 Future（不刷新控件）
        final FavAdd? _favAdd = await (_favInfoFuture ?? Future.value(null));
        _favnote = _favAdd?.favNote;
        if (_favnote == null) {
          showToast('加载收藏备注失败，请重试');
          return null;
        }
      }

      try {
        if (_favcat != 'l') {
          await galleryAddFavorite(
            gid,
            token,
            favcat: _favcat,
            favnote: _favnote,
          );
        } else {
          final GalleryProvider? localProvider = _localFavProviderForGid(gid);
          if (localProvider == null) {
            throw StateError('gallery provider not found: $gid');
          }
          _localFavController.addLocalFav(localProvider);
          logger.d('addLocalFav');
        }
      } catch (e) {
        rethrow;
      }
      _applyFavCounts(_favcat, oriFavcat);

      return result;
    } else {
      return null;
    }
  }

  Future<Favcat> addToLastFavcat(
    String gid,
    String token,
    String _lastFavcat, {
    String oriFavcat = '',
    String oriFavnote = '',
  }) async {
    final String? _memberIdAtStart = Get.isRegistered<UserController>()
        ? Get.find<UserController>().user.value.memberId
        : null;
    // 按 favId 定位标题（不能 int.parse：本地分类 'l' 不是数字）
    final List<Favcat> _favcats = Global.profile.user.favcat ?? <Favcat>[];
    final int _favIdx =
        _favcats.indexWhere((element) => element.favId == _lastFavcat);
    final String _favTitle =
        _favIdx >= 0 ? _favcats[_favIdx].favTitle : '...';

    if (_lastFavcat == 'l') {
      // 本地收藏：走本地逻辑，不发网络变更（无列表控制器时用详情页 provider）
      final GalleryProvider? localProvider = _localFavProviderForGid(gid);
      if (localProvider == null) {
        throw StateError('gallery provider not found: $gid');
      }
      _localFavController.addLocalFav(localProvider);
      logger.d('addLocalFav');
    } else {
      // 快捷改分类也要保护旧备注：先可靠读回旧备注；读不到就不提交
      String? note;
      if (oriFavnote.isNotEmpty) {
        note = oriFavnote;
      } else {
        try {
          final FavAdd favAdd = await galleryGetFavorite(gid, token);
          note = favAdd.favNote;
        } catch (e) {
          logger.w('快捷收藏预读旧备注失败: $e');
        }
      }
      if (note == null) {
        // 旧备注未知（读取失败 / 缺 favNote 字段）→ 不写，给可重试反馈
        throw const FavoriteMutationException(FavoriteMutationFailure.unconfirmed);
      }
      if (Get.isRegistered<UserController>() &&
          Get.find<UserController>().user.value.memberId != _memberIdAtStart) {
        throw const FavoriteMutationException(
            FavoriteMutationFailure.accountChanged);
      }
      await galleryAddFavorite(gid, token, favcat: _lastFavcat, favnote: note);
    }
    _applyFavCounts(_lastFavcat, oriFavcat);
    return Favcat(favTitle: _favTitle, favId: _lastFavcat);
  }

  /// 删除收藏
  Future<void> delFav(String favcat, String gid, String token) async {
    final bool inLocal = _localFavController.contains(gid);
    // 空分类但确有本地记录 → 按 l 处理；没有任何记录 → 安全退出
    if (favcat.isEmpty) {
      if (!inLocal) {
        return;
      }
      favcat = 'l';
    }
    if (favcat == 'l') {
      logger.t('取消本地收藏');
      _localFavController.removeFavByGid(gid);
      _favoriteSelectorController.syncLocalCount();
    } else {
      logger.t('取消网络收藏');
      await galleryAddFavorite(gid, token);
      _favoriteSelectorController.decrease(favcat);
      // 同时存在本地记录时保留本地收藏（不隐式删除）
    }
  }
}
