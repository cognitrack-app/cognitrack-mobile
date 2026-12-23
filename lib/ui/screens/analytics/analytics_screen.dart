/// Analytics screen — Switch Velocity, Temporal Heatmap, Brain Load, Recovery Coefficient.
library;

import 'dart:math';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_spacing.dart';
import '../../theme/app_text_styles.dart';
import '../../widgets/nt_card.dart';
import '../../widgets/nt_chip.dart';
import '../../widgets/nt_label.dart';
import '../../widgets/shimmer_card.dart';
import '../../widgets/wm_strain_bar.dart';
import '../../../core/providers/analytics_provider.dart';

class AnalyticsScreen extends StatefulWidget {
  const AnalyticsScreen({super.key});

  @override
  State<AnalyticsScreen> createState() => _AnalyticsScreenState();
}

class _AnalyticsScreenState extends State<AnalyticsScreen> {
  bool _loaded = false;

  // Load exactly once on first insert. didChangeDependencies re-fires on
  // every ancestor rebuild which called load() → loading=true → shimmer
  // flash on every unrelated rebuild. Use initState + a guard flag instead.
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_loaded) {
        _loaded = true;
        context.read<AnalyticsProvider>().load();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<AnalyticsProvider>();
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: SafeArea(
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _buildHeader(p)),
            if (p.live) SliverToBoxAdapter(child: Padding(padding: const EdgeInsets.all(12), child: Text(p.sourceStatus,style:AppTextStyles.body))),
            SliverToBoxAdapter(child: _buildVelocitySection(p)),
            SliverToBoxAdapter(child: _buildHeatmap(p)),
            SliverToBoxAdapter(child: _buildBrainLoad(p)),
            SliverToBoxAdapter(child: _buildRecoveryCoeff(p)),
            const SliverToBoxAdapter(child: SizedBox(height: 24)),
          ],
        ),
      ),
    );
  }

  // ── Header ─────────────────────────────────────────────────────────────────

  Widget _buildHeader(AnalyticsProvider p) => Padding(
        padding: const EdgeInsets.fromLTRB(AppSpacing.lg, 12, AppSpacing.lg, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                // Fix #12: Removed duplicate centred 'ANALYTICS' chip label.
                // Stitch header has a single bold title, not two stacked labels.
                const Spacer(),
                IconButton(
                  icon: Stack(
                    alignment: Alignment.center,
                    children: [
                      const Icon(Icons.settings_outlined,
                          color: AppColors.textPrimary),
                      if (p.breachCount > 0)
                        Positioned(
                          right: 0,
                          top: 0,
                          child: Container(
                            padding: const EdgeInsets.all(2),
                            decoration: const BoxDecoration(
                              color: AppColors.red,
                              shape: BoxShape.circle,
                            ),
                            constraints: const BoxConstraints(
                                minWidth: 12, minHeight: 12),
                            child: Text(
                              p.breachCount.toString(),
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 8),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                    ],
                  ),
                  onPressed: () {},
                ),
              ],
            ),
            Text('S3 ANALYTICS',
                style: AppTextStyles.cardTitle.copyWith(
                  fontWeight: FontWeight.w800,
                  letterSpacing: 3,
                  fontSize: 18,
                )),
            const SizedBox(height: 4),
            Text(p.live ? 'Server-derived activity metrics' : 'DEMO DATA',
                style: AppTextStyles.chipLabel
                    .copyWith(color: AppColors.textMuted)),
          ],
        ),
      );

  // ── Switch Velocity bar chart ──────────────────────────────────────────────

  Widget _buildVelocitySection(AnalyticsProvider p) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.lg, 20, AppSpacing.lg, 0),
      child: NtCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const NtLabel('OBSERVED SWITCHES'),
          const SizedBox(height: AppSpacing.xs),
          Row(children: [
            Text('Switch Velocity', style: AppTextStyles.sectionHead),
            const Spacer(),
            if (!p.loading && p.breachCount > 0)
              NtChip('${p.breachCount} BREACHES TODAY', color: AppColors.red),
          ]),
          const SizedBox(height: AppSpacing.md),
          if (p.loading)
            const ShimmerCard(height: 180)
          else
            RepaintBoundary(
              child: p.todayHourlyBars.isEmpty ? Text('Hourly counts unavailable',style:AppTextStyles.body) : _VelocityChart(bars: p.todayHourlyBars, critical: p.criticalThreshold, baseline: p.baseline),
            ),
        ]),
      ),
    );
  }

  // ── Temporal Heatmap ──────────────────────────────────────────────────────

  Widget _buildHeatmap(AnalyticsProvider p) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.lg, 12, AppSpacing.lg, 0),
      child: NtCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const NtLabel('TEMPORAL DENSITY'),
          const SizedBox(height: AppSpacing.xs),
          Text('Temporal Density Heatmap', style: AppTextStyles.sectionHead),
          Text('7-DAY ANALYSIS (24HR CYCLES)', style: AppTextStyles.chipLabel),
          const SizedBox(height: AppSpacing.md),
          if (p.loading)
            const ShimmerCard(height: 120)
          else
            _TemporalHeatmap(
              grid: p.heatmapGrid,
              dayLabels: p.heatmapDayLabels,
              peakCell: p.heatmapPeakCell,
              peakValue: p.heatmapPeak,
            ),
        ]),
      ),
    );
  }

  // ── Brain Load ────────────────────────────────────────────────────────────

  Widget _buildBrainLoad(AnalyticsProvider p) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.lg, 12, AppSpacing.lg, 0),
      child: NtCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const NtLabel('COMPONENT METRICS'),
          const SizedBox(height: AppSpacing.xs),
          Text('Brain Load', style: AppTextStyles.sectionHead),
          const SizedBox(height: AppSpacing.md),
          if (p.loading)
            const ShimmerCard(height: 100)
          else if (!p.hasObservedMetrics) Text('Metrics unavailable', style: AppTextStyles.body)
          else ...[
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('WM STRAIN', style: AppTextStyles.chipLabel),
                Row(
                  children: [
                    Text('${p.wmStrain.toStringAsFixed(0)}%',
                        style: AppTextStyles.metricValue
                            .copyWith(color: AppColors.red, fontSize: 20)),
                    if (!p.live && p.todayHourlyBars.isNotEmpty) ...[
                      const SizedBox(width: 12),
                      SizedBox(
                        width: 64,
                        height: 32,
                        child: CustomPaint(painter: _WaveformPainter()),
                      ),
                    ],
                  ],
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            WmStrainBar(value: p.wmStrain / 100, showPercent: false),
            const SizedBox(height: AppSpacing.md),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('Attention Decay', style: AppTextStyles.body),
                Text(p.attentionDecayLabel, style: AppTextStyles.cardTitle),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(p.live ? 'Switch intensity index' : 'Neural Noise', style: AppTextStyles.body),
                Row(children: [
                  Text(p.neuralNoise == null ? '—' : '${p.neuralNoise!.toStringAsFixed(1)} (index)',
                      style: AppTextStyles.cardTitle
                          .copyWith(color: AppColors.red)),
                  const SizedBox(width: 4),
                  const Icon(Icons.analytics, size: 14, color: AppColors.red),
                ]),
              ],
            ),
          ],
        ]),
      ),
    );
  }

  // ── Recovery Coefficient chart ────────────────────────────────────────────

  Widget _buildRecoveryCoeff(AnalyticsProvider p) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.lg, 12, AppSpacing.lg, 0),
      child: NtCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(p.live ? 'Inverse load index' : 'Recovery Coefficient', style: AppTextStyles.sectionHead),
          const SizedBox(height: 4),
          Text(p.live ? 'Positive-load hours only; not measured recovery' : 'Demo efficiency before vs after recess',
              style: AppTextStyles.body),
          const SizedBox(height: AppSpacing.sm),
          if (!p.live) Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              _legendDot(AppColors.chartGray, 'Pre-Break'),
              const SizedBox(width: 12),
              _legendDot(AppColors.red, 'Post-Break'),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          if (p.loading)
            const ShimmerCard(height: 160)
          else
            RepaintBoundary(
              child: p.live ? Column(children: p.serverRecoveryCoefficients.entries.map((e) => Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Row(children:[Text(e.key,style:AppTextStyles.body),const Spacer(),Text(e.value == null ? '—' : '${e.value!.toStringAsFixed(0)}% (model)',style:AppTextStyles.body)]))).toList()) : _RecoveryChart(periods: p.recoveryCoeff),
            ),
        ]),
      ),
    );
  }

  Widget _legendDot(Color c, String label) => Row(children: [
        Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(shape: BoxShape.circle, color: c)),
        const SizedBox(width: 4),
        Text(label, style: AppTextStyles.chipLabel),
      ]);
}

// ── Switch Velocity Bar Chart ─────────────────────────────────────────────────

class _VelocityChart extends StatelessWidget {
  const _VelocityChart({required this.bars, required this.critical, required this.baseline});

  final List<double> bars;
  final double critical, baseline;

  @override
  Widget build(BuildContext context) {
    final groups = bars.asMap().entries.map((e) {
      final isBreached = e.value > critical;
      return BarChartGroupData(
        x: e.key,
        barRods: [
          BarChartRodData(
            toY: e.value,
            color: isBreached ? AppColors.red : AppColors.chartGray,
            width: 6,
            borderRadius: BorderRadius.circular(3),
          ),
        ],
      );
    }).toList();

    return SizedBox(
      height: 180,
      child: BarChart(
        BarChartData(
          backgroundColor: Colors.transparent,
          borderData: FlBorderData(show: false),
          gridData: const FlGridData(show: false),
          titlesData: FlTitlesData(
            bottomTitles: AxisTitles(
              sideTitles: SideTitles(
                showTitles: true,
                reservedSize: 22,
                getTitlesWidget: (val, _) {
                  final h = val.toInt();
                  final currentHour = DateTime.now().hour;
                  if (h == 8) {
                    return SideTitleWidget(
                        axisSide: AxisSide.bottom, child: _axisLabel('08:00'));
                  }
                  if (h == 20) {
                    return SideTitleWidget(
                        axisSide: AxisSide.bottom, child: _axisLabel('20:00'));
                  }
                  if (h == currentHour && h != 8 && h != 20) {
                    return SideTitleWidget(
                        axisSide: AxisSide.bottom, child: _axisLabel('NOW'));
                  }
                  return const SizedBox.shrink();
                },
              ),
            ),
            leftTitles:
                const AxisTitles(sideTitles: SideTitles(showTitles: false)),
            topTitles:
                const AxisTitles(sideTitles: SideTitles(showTitles: false)),
            rightTitles:
                const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          ),
          maxY: max(critical * 1.15, max(baseline, bars.fold<double>(0, max)) * 1.1),
          extraLinesData: ExtraLinesData(horizontalLines: [
            HorizontalLine(
              y: critical,
              color: AppColors.red.withValues(alpha: 0.6),
              strokeWidth: 1,
              dashArray: [4, 4],
              label: HorizontalLineLabel(
                show: true,
                alignment: Alignment.topLeft,
                padding: const EdgeInsets.only(left: 4, bottom: 2),
                labelResolver: (_) => 'THR ${critical.toStringAsFixed(0)}',
                style: AppTextStyles.chipLabel.copyWith(
                  color: AppColors.red,
                  fontSize: 8,
                ),
              ),
            ),
            HorizontalLine(
              y: baseline,
              color: AppColors.textMuted.withValues(alpha: 0.4),
              strokeWidth: 1,
              dashArray: [4, 4],
              label: HorizontalLineLabel(
                show: true,
                alignment: Alignment.topLeft,
                padding: const EdgeInsets.only(left: 4, bottom: 2),
                labelResolver: (_) => 'BASE ${baseline.toStringAsFixed(0)}',
                style: AppTextStyles.chipLabel.copyWith(fontSize: 8),
              ),
            ),
          ]),
          barGroups: groups,
        ),
      ),
    );
  }

  Widget _axisLabel(String text) => Text(
        text,
        style: AppTextStyles.chipLabel.copyWith(fontSize: 9),
        textAlign: TextAlign.center,
      );
}

// ── Temporal Heatmap ──────────────────────────────────────────────────────────

class _TemporalHeatmap extends StatelessWidget {
  const _TemporalHeatmap({
    required this.grid,
    required this.dayLabels,
    required this.peakCell,
    required this.peakValue,
  });

  final List<List<double>> grid;
  final List<String> dayLabels;
  final (int, int) peakCell;
  final double peakValue;

  Color _cellColor(double v) {
    final value = v / 100.0;
    if (value < 0.05) return Colors.white.withValues(alpha: 0.05);
    if (value < 0.1) return Colors.white.withValues(alpha: 0.10);
    if (value < 0.2) return Colors.white.withValues(alpha: 0.20);
    if (value < 0.3) return Colors.white.withValues(alpha: 0.40);
    if (value < 0.4) return const Color(0xFF301010);
    if (value < 0.55) return const Color(0xFF501010);
    if (value < 0.7) return const Color(0xFF801010);
    if (value < 0.85) return const Color(0xFFA01010);
    if (value < 0.95) return const Color(0xFFCC1020);
    return const Color(0xFFFF1A2B);
  }

  @override
  Widget build(BuildContext context) {
    const hourLabels = ['08', '10', '12', '14', '16', '18', '20'];
    final showHours = List.generate(13, (i) => i + 8); // 08–20

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Hour header — left: 32 matches the SizedBox(width:32) day-label
        // prefix on each row so columns stay perfectly aligned.
        Padding(
          padding: const EdgeInsets.only(left: 32),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: hourLabels
                .map((h) => SizedBox(
                      width: 14,
                      child: Text(
                        h,
                        style: AppTextStyles.chipLabel.copyWith(fontSize: 9),
                        textAlign: TextAlign.center,
                      ),
                    ))
                .toList(),
          ),
        ),
        const SizedBox(height: 4),
        // Grid rows
        ...List.generate(min(grid.length, 7), (rowIdx) {
          final dayData = grid[rowIdx];
          final label = rowIdx < dayLabels.length ? dayLabels[rowIdx] : '';
          return Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Row(
              children: [
                SizedBox(
                  width: 32,
                  child: Text(label,
                      style: AppTextStyles.chipLabel.copyWith(fontSize: 9)),
                ),
                Expanded(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: showHours.map((h) {
                      final v = h < dayData.length ? dayData[h] : null;
                      return Container(
                        width: 14,
                        height: 14,
                        margin: const EdgeInsets.symmetric(horizontal: 1),
                        decoration: BoxDecoration(
                          color: v == null ? Colors.transparent : _cellColor(v),
                          border: v == null ? Border.all(color: AppColors.textMuted.withValues(alpha: 0.3)) : null,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      );
                    }).toList(),
                  ),
                ),
              ],
            ),
          );
        }),
        const SizedBox(height: AppSpacing.sm),
        // Legend
        Wrap(spacing: 8, runSpacing: 4, children: [
          _legendCell(Colors.transparent, 'Missing / unaligned'),
          _legendCell(AppColors.chartIdle, 'Observed zero'),
          const SizedBox(width: 8),
          _legendCell(AppColors.chartStrain, 'Strain'),
          const SizedBox(width: 8),
          if (peakValue > 0)
            _legendCell(AppColors.chartRed,
                'Peak observed: ${peakValue.toStringAsFixed(0)}% Load @ ${dayLabels.isNotEmpty && peakCell.$1 < dayLabels.length ? dayLabels[peakCell.$1] : ""} ${(peakCell.$2).toString().padLeft(2, "0")}:00')
          else
            _legendCell(AppColors.chartRed, 'Peak'),
        ]),
      ],
    );
  }

  Widget _legendCell(Color c, String label) => Row(mainAxisSize: MainAxisSize.min, children: [
        Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
                color: c, border: c == Colors.transparent ? Border.all(color: AppColors.textMuted) : null, borderRadius: BorderRadius.circular(2))),
        const SizedBox(width: 4),
        Text(label, style: AppTextStyles.chipLabel.copyWith(fontSize: 9)),
      ]);
}

// ── Recovery Coefficient Bar Chart ────────────────────────────────────────────

class _RecoveryChart extends StatelessWidget {
  const _RecoveryChart({required this.periods});

  final Map<String, Map<String, double>> periods;

  @override
  Widget build(BuildContext context) {
    final keys = periods.keys.toList();
    final groups = keys.asMap().entries.map((e) {
      final pre = periods[e.value]!['pre'] ?? 0;
      final post = periods[e.value]!['post'] ?? 0;
      return BarChartGroupData(
        x: e.key,
        groupVertically: false,
        barsSpace: 4,
        barRods: [
          BarChartRodData(
              toY: pre,
              color: AppColors.chartGray,
              width: 14,
              borderRadius: BorderRadius.circular(3)),
          BarChartRodData(
              toY: post,
              color: AppColors.red,
              width: 14,
              borderRadius: BorderRadius.circular(3)),
        ],
      );
    }).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: 140,
          child: BarChart(
            BarChartData(
              backgroundColor: Colors.transparent,
              borderData: FlBorderData(show: false),
              gridData: const FlGridData(show: false),
              maxY: 100,
              titlesData: FlTitlesData(
                bottomTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    reservedSize: 22,
                    getTitlesWidget: (val, _) {
                      final i = val.toInt();
                      if (i < 0 || i >= keys.length) {
                        return const SizedBox.shrink();
                      }
                      final abbr = keys[i].length > 3
                          ? keys[i].substring(0, 3).toUpperCase()
                          : keys[i].toUpperCase();
                      return SideTitleWidget(
                        axisSide: AxisSide.bottom,
                        child: Text(
                          abbr,
                          style: AppTextStyles.chipLabel.copyWith(fontSize: 9),
                        ),
                      );
                    },
                  ),
                ),
                leftTitles:
                    const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                topTitles:
                    const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                rightTitles:
                    const AxisTitles(sideTitles: SideTitles(showTitles: false)),
              ),
              barGroups: groups,
            ),
          ),
        ),
        // GAP-08 FIX: _RecoveryChart only rendered pre/post bar heights and
        // never read the 'delta' key. The '+25% MORNING' trending labels
        // visible in the design were never rendered. Added a delta row below
        // each bar group, coloured green for positive delta, red for negative.
        const SizedBox(height: 6),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: keys.map((k) {
            final delta = periods[k]!['delta'] ?? 0;
            final isPos = delta >= 0;
            final label = '${isPos ? '+' : ''}${delta.toStringAsFixed(0)}%';
            return Text(
              label,
              style: AppTextStyles.chipLabel.copyWith(
                fontSize: 9,
                color: isPos ? AppColors.red : AppColors.textMuted,
                fontWeight: FontWeight.bold,
              ),
            );
          }).toList(),
        ),
      ],
    );
  }
}

class _WaveformPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = AppColors.red.withValues(alpha: 0.6)
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    final path = Path();
    path.moveTo(0, size.height * 0.5);
    path.quadraticBezierTo(size.width * 0.1, size.height * 0.1,
        size.width * 0.2, size.height * 0.5);
    path.quadraticBezierTo(size.width * 0.3, size.height * 0.9,
        size.width * 0.4, size.height * 0.5);
    path.quadraticBezierTo(size.width * 0.5, size.height * 0.1,
        size.width * 0.6, size.height * 0.5);
    path.quadraticBezierTo(size.width * 0.7, size.height * 0.9,
        size.width * 0.8, size.height * 0.5);
    path.quadraticBezierTo(size.width * 0.9, size.height * 0.1,
        size.width * 1.0, size.height * 0.5);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_) => false;
}
