import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import '../models.dart';
import '../services/backup_repository.dart';

/// 原图 / 视频查看页：点击首页缩略图后加载原文件
/// - 图片：支持双指缩放，左右滑动切换同类型文件
/// - 视频：在线播放（服务端支持 Range 拖动进度）
/// - 右上角或底部按钮可把当前文件恢复到手机相册
class MediaViewerPage extends StatefulWidget {
  const MediaViewerPage({
    super.key,
    required this.repo,
    required this.files,
    required this.initialIndex,
  });

  final BackupRepository repo;
  final List<BackedUpFile> files;
  final int initialIndex;

  @override
  State<MediaViewerPage> createState() => _MediaViewerPageState();
}

class _MediaViewerPageState extends State<MediaViewerPage> {
  late final PageController _pageController;
  late int _index;
  bool _restoring = false;

  BackupRepository get repo => widget.repo;
  BackedUpFile get current => widget.files[_index];

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, widget.files.length - 1);
    _pageController = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _restoreCurrent() async {
    if (_restoring) return;
    final f = current;
    setState(() => _restoring = true);
    final progress = ValueNotifier<double?>(null);
    final message = ValueNotifier<String>('准备下载${f.isVideo ? '视频' : '原图'}…');
    final nav = Navigator.of(context);
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: const Text('恢复到手机'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ValueListenableBuilder<String>(
              valueListenable: message,
              builder: (_, m, _) => Text(m, maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(height: 14),
            ValueListenableBuilder<double?>(
              valueListenable: progress,
              builder: (_, p, _) => LinearProgressIndicator(value: p),
            ),
          ],
        ),
      ),
    ));
    RestoreOutcome outcome;
    try {
      outcome = await repo.restore(
        [f],
        onDownloadProgress: (received, total) {
          if (total > 0) {
            progress.value = (received / total).clamp(0.0, 1.0);
            message.value = '正在下载 ${(received / total * 100).toStringAsFixed(0)}%';
          } else {
            message.value = '正在下载 ${formatBytes(received)}';
          }
        },
      );
    } catch (e) {
      outcome = RestoreOutcome(saved: 0, failures: ['$e']);
    }
    progress.dispose();
    message.dispose();
    if (nav.canPop()) nav.pop();
    if (!mounted) return;
    setState(() => _restoring = false);
    if (outcome.ok) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('已保存到手机相册：${f.name}')));
    } else {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('恢复失败'),
          content: Text(outcome.failures.join('\n')),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了'))],
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final f = current;
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.black.withValues(alpha: 0.35),
        foregroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleSpacing: 0,
        titleTextStyle: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w600),
        iconTheme: const IconThemeData(color: Colors.white),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(f.name, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600), maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              '${f.deviceName}${f.deviceModel.isNotEmpty ? ' · ${f.deviceModel}' : ''} · ${formatBytes(f.size)}',
              style: TextStyle(fontSize: 11.5, color: Colors.white.withValues(alpha: 0.75), fontWeight: FontWeight.w400),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '恢复到手机',
            onPressed: _restoring ? null : _restoreCurrent,
            icon: _restoring
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : const Icon(Icons.download_rounded),
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          PageView.builder(
            controller: _pageController,
            itemCount: widget.files.length,
            onPageChanged: (i) => setState(() => _index = i),
            itemBuilder: (context, i) {
              final file = widget.files[i];
              final active = i == _index;
              return file.isVideo
                  ? _VideoPage(repo: repo, file: file, active: active)
                  : _ImagePage(repo: repo, file: file, active: active);
            },
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              padding: EdgeInsets.fromLTRB(16, 28, 16, MediaQuery.of(context).padding.bottom + 14),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black.withValues(alpha: 0.72)],
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Icon(Icons.schedule_rounded, size: 14, color: Colors.white.withValues(alpha: 0.7)),
                      const SizedBox(width: 4),
                      Text(
                        '备份于 ${formatTime(f.backedUpAt)}',
                        style: TextStyle(color: Colors.white.withValues(alpha: 0.75), fontSize: 12),
                      ),
                      const Spacer(),
                      if (widget.files.length > 1)
                        Text(
                          '${_index + 1} / ${widget.files.length}',
                          style: TextStyle(color: Colors.white.withValues(alpha: 0.75), fontSize: 12),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    height: 46,
                    child: FilledButton.icon(
                      onPressed: _restoring ? null : _restoreCurrent,
                      icon: const Icon(Icons.download_done_rounded, size: 20),
                      label: Text(_restoring ? '正在恢复…' : '恢复到手机相册'),
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: Colors.black87,
                        disabledBackgroundColor: Colors.white.withValues(alpha: 0.5),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 图片页：先显示缩略图，再加载原图（加载完成后替换，支持缩放）
class _ImagePage extends StatefulWidget {
  const _ImagePage({required this.repo, required this.file, required this.active});

  final BackupRepository repo;
  final BackedUpFile file;
  final bool active;

  @override
  State<_ImagePage> createState() => _ImagePageState();
}

class _ImagePageState extends State<_ImagePage> {
  File? _original;
  File? _thumb;
  String? _error;
  double? _progress;
  bool _loading = false;
  final TransformationController _transform = TransformationController();

  @override
  void initState() {
    super.initState();
    widget.repo.loadThumb(widget.file).then((t) {
      if (mounted && t != null) setState(() => _thumb = t);
    });
    if (widget.active) unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant _ImagePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && _original == null && !_loading && _error == null) {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading || _original != null) return;
    setState(() {
      _loading = true;
      _error = null;
      _progress = null;
    });
    try {
      final file = await widget.repo.ensureOriginal(widget.file, onProgress: (received, total) {
        if (!mounted) return;
        setState(() => _progress = total > 0 ? (received / total).clamp(0.0, 1.0) : null);
      });
      if (!mounted) return;
      setState(() {
        _original = file;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e is Exception ? e.toString() : '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_original != null) {
      return InteractiveViewer(
        transformationController: _transform,
        minScale: 1,
        maxScale: 5,
        child: Center(
          child: Image.file(
            _original!,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => const _ViewerMessage(icon: Icons.broken_image_outlined, text: '图片无法解码'),
          ),
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        if (_thumb != null)
          Center(
            child: Image.file(
              _thumb!,
              fit: BoxFit.contain,
              color: Colors.white.withValues(alpha: 0.55),
              colorBlendMode: BlendMode.modulate,
              filterQuality: FilterQuality.low,
            ),
          ),
        if (_error != null)
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const _ViewerMessage(icon: Icons.cloud_off_rounded, text: '原图加载失败'),
                const SizedBox(height: 10),
                Text(_error!, style: const TextStyle(color: Colors.white60, fontSize: 12), textAlign: TextAlign.center),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: _load,
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white38)),
                  child: const Text('重试'),
                ),
              ],
            ),
          )
        else
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 34,
                  height: 34,
                  child: CircularProgressIndicator(value: _progress, strokeWidth: 2.6, color: Colors.white),
                ),
                const SizedBox(height: 12),
                Text(
                  _progress != null ? '正在加载原图 ${(_progress! * 100).toStringAsFixed(0)}%' : '正在加载原图…',
                  style: const TextStyle(color: Colors.white70, fontSize: 12.5),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 视频页：在线播放原视频（需电脑端支持 Range）
class _VideoPage extends StatefulWidget {
  const _VideoPage({required this.repo, required this.file, required this.active});

  final BackupRepository repo;
  final BackedUpFile file;
  final bool active;

  @override
  State<_VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<_VideoPage> {
  VideoPlayerController? _controller;
  bool _initializing = false;
  String? _error;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    if (widget.active) unawaited(_init());
  }

  @override
  void didUpdateWidget(covariant _VideoPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && _controller == null && !_initializing && _error == null) {
      unawaited(_init());
    }
    if (!widget.active && (_controller?.value.isPlaying ?? false)) {
      _controller?.pause();
    }
  }

  Future<void> _init() async {
    if (_initializing || _controller != null) return;
    setState(() {
      _initializing = true;
      _error = null;
    });
    final url = '${widget.repo.activeBaseUrl}/api/files/${widget.file.id}/content';
    final c = VideoPlayerController.networkUrl(Uri.parse(url), httpHeaders: widget.repo.mediaHeaders);
    try {
      await c.initialize();
      if (!mounted) {
        await c.dispose();
        return;
      }
      c.addListener(_onTick);
      _ticker = Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (mounted && (c.value.isPlaying || c.value.isBuffering)) setState(() {});
      });
      setState(() {
        _controller = c;
        _initializing = false;
      });
    } catch (e) {
      await c.dispose();
      if (!mounted) return;
      setState(() {
        _initializing = false;
        _error = '视频播放失败：$e';
      });
    }
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _controller?.removeListener(_onTick);
    _controller?.dispose();
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    if (c != null && c.value.isInitialized) {
      final v = c.value;
      return Center(
        child: AspectRatio(
          aspectRatio: v.aspectRatio == 0 ? 16 / 9 : v.aspectRatio,
          child: Stack(
            fit: StackFit.expand,
            children: [
              VideoPlayer(c),
              if (!v.isPlaying)
                Center(
                  child: GestureDetector(
                    onTap: () async {
                      await c.play();
                      setState(() {});
                    },
                    child: Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.45), shape: BoxShape.circle),
                      child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 40),
                    ),
                  ),
                ),
              Positioned(
                left: 8,
                right: 8,
                bottom: 96,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    VideoProgressIndicator(
                      c,
                      allowScrubbing: true,
                      colors: const VideoProgressColors(playedColor: Colors.white, bufferedColor: Colors.white38, backgroundColor: Colors.white24),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        GestureDetector(
                          onTap: () async {
                            if (v.isPlaying) {
                              await c.pause();
                            } else {
                              await c.play();
                            }
                            setState(() {});
                          },
                          child: Container(
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.45), shape: BoxShape.circle),
                            child: Icon(v.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded, color: Colors.white, size: 22),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text('${_fmt(v.position)} / ${_fmt(v.duration)}', style: const TextStyle(color: Colors.white, fontSize: 12)),
                        const Spacer(),
                        IconButton(
                          tooltip: v.volume == 0 ? '取消静音' : '静音',
                          onPressed: () async {
                            await c.setVolume(v.volume == 0 ? 1 : 0);
                            setState(() {});
                          },
                          icon: Icon(v.volume == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded, color: Colors.white, size: 20),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        FutureBuilder<File?>(
          future: widget.repo.loadThumb(widget.file),
          builder: (_, snap) {
            final thumb = snap.data;
            if (thumb == null) return const SizedBox.shrink();
            return Center(
              child: Image.file(
                thumb,
                fit: BoxFit.contain,
                color: Colors.white.withValues(alpha: 0.5),
                colorBlendMode: BlendMode.modulate,
              ),
            );
          },
        ),
        if (_error != null)
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const _ViewerMessage(icon: Icons.videocam_off_outlined, text: '无法在线播放'),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: Text(_error!, style: const TextStyle(color: Colors.white60, fontSize: 12), textAlign: TextAlign.center),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: _init,
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white38)),
                  child: const Text('重试'),
                ),
                const SizedBox(height: 6),
                const Text('也可以点下方「恢复到手机相册」下载后播放', style: TextStyle(color: Colors.white54, fontSize: 12)),
              ],
            ),
          )
        else
          const Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(width: 34, height: 34, child: CircularProgressIndicator(strokeWidth: 2.6, color: Colors.white)),
                SizedBox(height: 12),
                Text('正在打开视频…', style: TextStyle(color: Colors.white70, fontSize: 12.5)),
              ],
            ),
          ),
      ],
    );
  }
}

class _ViewerMessage extends StatelessWidget {
  const _ViewerMessage({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: Colors.white70, size: 42),
        const SizedBox(height: 10),
        Text(text, style: const TextStyle(color: Colors.white70, fontSize: 14)),
      ],
    );
  }
}
