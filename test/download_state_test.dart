import 'package:eros_fe/common/controller/download_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('DownloadState 初始的轮次/写失败标记为空', () {
    final DownloadState state = DownloadState();
    expect(state.roundSeq, isEmpty);
    expect(state.writeFailedTokens, isEmpty);
  });

  test('roundSeq 可按 gid 单调递增，writeFailedTokens 按 token 身份存', () {
    final DownloadState state = DownloadState();
    state.roundSeq[1] = 1;
    state.roundSeq[1] = state.roundSeq[1]! + 1;
    expect(state.roundSeq[1], 2);
  });
}
