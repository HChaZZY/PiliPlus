import 'package:PiliPlus/common/style.dart';
import 'package:PiliPlus/services/playback_trace.dart';
import 'package:material_ui/material_ui.dart';

class PlaybackStatsDialog extends StatelessWidget {
  const PlaybackStatsDialog({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: PlaybackTrace.recent,
      builder: (context, records, _) => AlertDialog(
        constraints: Style.dialogFixedConstraints,
        title: const Text('播放性能统计'),
        content: records.isEmpty
            ? const Text('暂无播放记录')
            : SizedBox(
                width: 420,
                height: MediaQuery.sizeOf(context).height * .55,
                child: ListView.separated(
                  itemCount: records.length + 1,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) => index == 0
                      ? _summary(context, records)
                      : _item(context, records[index - 1]),
                ),
              ),
        actions: [
          if (records.isNotEmpty)
            const TextButton(onPressed: PlaybackTrace.clear, child: Text('清空')),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _summary(BuildContext context, List<PlaybackRecord> records) {
    final style = TextTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final measured in [true, false])
          if (PlaybackTrace.percentiles(
                records
                    .where((r) => r.rendered == measured)
                    .map((r) => r.firstMs),
              )
              case final stats?) ...[
            Text(
              '${measured ? '实测' : '估算'}首帧 · ${stats.count} 次',
              style: style.titleSmall,
            ),
            Text('P50  ${stats.p50} ms     P95  ${stats.p95} ms'),
            const SizedBox(height: 8),
          ],
        Text(
          '本机近 7 天，最多 40 次。卡顿率为首帧后缓冲时间占比，扣除暂停和拖动。'
          '前 5 秒按交付给播放器的数据估算。额外下载为接收量减交付量，含在途和预取，最低为 0。'
          '未测或样本不足显示为 —。',
          style: style.bodySmall,
        ),
        const SizedBox(height: 12),
      ],
    );
  }

  String _latency(int? ms, bool rendered) =>
      ms == null ? '—' : '$ms ms（${rendered ? '实测' : '估算'}）';

  String _size(int? bytes) {
    if (bytes == null) return '—';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
    return '${(bytes / 1048576).toStringAsFixed(1)} MiB';
  }

  Widget _item(BuildContext context, PlaybackRecord row) {
    final style = TextTheme.of(context);
    final ratio = row.stallRatio;
    final speed = row.mbps;
    final tags = [
      row.mode,
      if (row.manual) '手动播放',
      if (row.preloaded) '预载',
      if (row.resumed) '续播',
      if (row.live) '本次',
    ];
    final stages = [
      for (final entry in PlaybackTrace.stages.entries)
        if (row.stage(entry.key) case final ms?) '${entry.value} $ms ms',
    ];
    return ExpansionTile(
      key: ObjectKey(row),
      tilePadding: EdgeInsets.zero,
      title: Text(
        '${row.time.toString().substring(5, 19)}  ${tags.join(' · ')}',
        style: style.titleSmall,
      ),
      subtitle: Text(
        [
          if (!row.audioOnly)
            row.preparedFrame
                ? '首帧已提前就绪'
                : '首帧 ${_latency(row.firstMs, row.rendered)}',
          if (!row.audioOnly) '拖动恢复 ${_latency(row.seekMs, row.seekRendered)}',
          '卡顿率 ${ratio == null ? '—' : '${(ratio * 100).toStringAsFixed(1)}%'}',
          '前 5 秒 ${speed == null ? '—' : '${speed.toStringAsFixed(2)} Mbps'}',
          '额外下载 ${_size(row.extraBytes)}',
        ].join('\n'),
        style: style.bodySmall,
      ),
      expandedAlignment: Alignment.centerLeft,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      childrenPadding: const EdgeInsets.only(bottom: 12),
      children: [
        if (row.peak case final peak?)
          Text('采样最高并发 $peak 路', style: style.bodySmall),
        if (stages.isNotEmpty)
          Text('自点击起：${stages.join('，')}', style: style.bodySmall),
      ],
    );
  }
}
