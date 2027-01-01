import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cronet_http/cronet_http.dart';
import 'package:dio/dio.dart';
import 'package:http/http.dart' as http;

/// dio HttpClientAdapter 桥接：Android 端使用 Cronet 网络栈（HTTP/2 + QUIC）
///
/// 注意：Cronet 使用系统代理设置（无自定义代理 API）。
/// 若应用依赖自定义代理（非系统代理），需在 Android 上启用系统代理/VPN。
class CronetDioAdapter implements HttpClientAdapter {
  // 共享单例 CronetClient：Cronet 每个引擎初始化都会注册一个广播接收器，
  // 若每个 adapter 都新建引擎，会累积撞上 Android 每进程 1000 个 receiver 上限
  // → IllegalStateException: Too many receivers 导致闪退。这里全局共享一个客户端。
  static CronetClient? _sharedClient;

  CronetDioAdapter()
      : _client = _sharedClient ??= CronetClient.defaultCronetEngine();

  final CronetClient _client;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.data is FormData) {
      return _sendMultipart(options, cancelFuture);
    }

    final _AbortState abort = _AbortState(options, cancelFuture);
    final request = http.AbortableRequest(options.method, options.uri,
        abortTrigger: abort.trigger.future);
    options.headers.forEach((k, v) {
      if (v != null) request.headers[k] = '$v';
    });
    request.followRedirects = options.followRedirects;
    request.maxRedirects = options.maxRedirects;

    // 优先使用 Dio 已编码好的请求字节流。
    // dio 的 transformer 会按 content-type 先把表单/JSON 编码成字节并经
    // requestStream 传入（options.data 仍是原始 Map）。此前这里对非 String 的
    // options.data 再次 jsonEncode，导致 urlencoded 表单发成 JSON body，而
    // content-type/content-length 仍按表单算 → 协议被破坏、站点返回 400。
    if (requestStream != null) {
      final bytes = await requestStream.expand((c) => c).toList();
      request.bodyBytes = bytes;
    } else if (options.data != null) {
      if (options.data is String) {
        request.body = options.data as String;
      } else {
        request.body = jsonEncode(options.data);
        request.headers.putIfAbsent('content-type', () => 'application/json');
      }
    }

    final streamed = await abort.send(() => _client.send(request));
    return _toResponseBody(streamed, abort);
  }

  Future<ResponseBody> _sendMultipart(
    RequestOptions options,
    Future<void>? cancelFuture,
  ) async {
    final fd = options.data as FormData;
    final _AbortState abort = _AbortState(options, cancelFuture);
    final mReq = http.AbortableMultipartRequest(options.method, options.uri,
        abortTrigger: abort.trigger.future);
    options.headers.forEach((k, v) {
      if (v == null) return;
      // dio 在 _transformData 阶段已用 dio 自己的 boundary 算好
      // content-type 与 content-length 写入 headers；但这里改用
      // http.MultipartRequest 重新组包，finalize() 会生成新的 boundary 并
      // 覆盖 content-type，却不会更新 content-length，导致发出的
      // content-length 与实际 body 长度不一致 → 服务器/Cloudflare 返回 400。
      // 因此这里不复制这两个头，交给 http 包按自己的 boundary 重新计算。
      final lowerKey = k.toLowerCase();
      if (lowerKey == 'content-type' || lowerKey == 'content-length') {
        return;
      }
      mReq.headers[k] = '$v';
    });
    for (final f in fd.fields) {
      mReq.fields[f.key] = f.value;
    }
    for (final f in fd.files) {
      final bytes = await f.value.finalize().expand((c) => c).toList();
      mReq.files.add(http.MultipartFile.fromBytes(
        f.key,
        bytes,
        filename: f.value.filename,
      ));
    }
    final streamed = await abort.send(() => _client.send(mReq));
    return _toResponseBody(streamed, abort);
  }

  // _sendWithCancel 已由 _AbortState 取代：每个请求独立 abortTrigger，取消与超时共用。

  ResponseBody _toResponseBody(
    http.StreamedResponse streamed,
    _AbortState abort,
  ) {
    final headers = <String, List<String>>{};
    streamed.headers.forEach((k, v) {
      headers[k] = [v];
    });

    // 包装原始流，使 cancelFuture 触发时能主动取消订阅，停止读取网络数据
    final controller = StreamController<Uint8List>();
    final subscription = streamed.stream.listen(
      (chunk) => controller.add(Uint8List.fromList(chunk)),
      onDone: () => controller.close(),
      onError: (Object e, StackTrace st) => controller.addError(e, st),
      cancelOnError: true,
    );

    // 下游取消（或 Dio 的接收空闲超时）→ 传回原始订阅并 abort 底层传输
    abort.trigger.future.then((_) {
      subscription.cancel();
      if (!controller.isClosed) {
        if (abort.userCancelled) {
          controller.addError(DioException(
            requestOptions: abort.options,
            type: DioExceptionType.cancel,
          ));
        }
        controller.close();
      }
    });

    return ResponseBody(
      controller.stream,
      streamed.statusCode,
      headers: headers,
      statusMessage: streamed.reasonPhrase,
      isRedirect: streamed.isRedirect,
    );
  }

  @override
  void close({bool force = false}) {
    _client.close();
  }
}

/// 每个请求独立的取消 / 响应头超时控制。
/// 用户取消与「等待响应头超时」都通过同一个 abortTrigger 中止 Cronet 请求，
/// 并保留最先触发的原因：用户取消立即退出；超时映射为可重试的 receiveTimeout。
class _AbortState {
  _AbortState(this.options, Future<void>? cancelFuture) {
    cancelFuture?.then((_) {
      _userCancelled = true;
      _trigger();
    });
  }

  final RequestOptions options;
  final Completer<void> trigger = Completer<void>();
  bool _userCancelled = false;
  bool _headerTimedOut = false;
  Timer? _headerTimer;

  bool get userCancelled => _userCancelled;

  void _trigger() {
    if (!trigger.isCompleted) {
      trigger.complete();
    }
  }

  Future<http.StreamedResponse> send(
      Future<http.StreamedResponse> Function() sendFn) async {
    final Duration? headerTimeout = options.receiveTimeout;
    if (headerTimeout != null && headerTimeout > Duration.zero) {
      _headerTimer = Timer(headerTimeout, () {
        if (!trigger.isCompleted) {
          _headerTimedOut = true;
          _trigger();
        }
      });
    }
    try {
      final http.StreamedResponse response = await sendFn();
      _headerTimer?.cancel();
      return response;
    } catch (e) {
      _headerTimer?.cancel();
      if (_userCancelled) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.cancel,
          error: e,
        );
      }
      if (_headerTimedOut) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
          error: e,
          message: 'waiting response headers timed out',
        );
      }
      rethrow;
    }
  }
}
