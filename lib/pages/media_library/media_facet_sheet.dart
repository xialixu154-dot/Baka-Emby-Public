import 'package:baka/services/media/media_facets.dart';
import 'package:flutter/material.dart';

/// All options come from the already indexed metadata; no network is called.
class MediaFacetSheet extends StatefulWidget {
  const MediaFacetSheet({
    super.key,
    required this.initial,
    required this.countries,
    required this.genres,
    required this.decades,
  });
  final MediaFacetFilter initial;
  final List<String> countries, genres;
  final List<int> decades;
  @override
  State<MediaFacetSheet> createState() => _MediaFacetSheetState();
}

class _MediaFacetSheetState extends State<MediaFacetSheet> {
  late Set<MediaCategory> _categories = {...widget.initial.categories};
  late Set<String> _countries = {...widget.initial.countries};
  late Set<String> _genres = {...widget.initial.genres};
  late Set<int> _decades = {...widget.initial.decades};
  late bool _unknownCategory = widget.initial.unknownCategory;
  late bool _unknownCountry = widget.initial.unknownCountry;
  late bool _unknownGenre = widget.initial.unknownGenre;
  late bool _unknownYear = widget.initial.unknownYear;

  Widget _section<T>(
    String title,
    Iterable<T> options,
    Set<T> selected,
    String Function(T) label,
    bool unknown,
    void Function(bool) setUnknown,
    String unknownLabel,
  ) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final value in options)
              FilterChip(
                label: Text(label(value)),
                selected: selected.contains(value),
                onSelected: (on) => setState(() {
                  if (on) {
                    selected.add(value);
                  } else {
                    selected.remove(value);
                  }
                }),
              ),
            FilterChip(
              label: Text(unknownLabel),
              selected: unknown,
              onSelected: (value) => setState(() => setUnknown(value)),
            ),
          ],
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => SafeArea(
    child: SizedBox(
      height: MediaQuery.sizeOf(context).height * .82,
      child: Column(
        children: [
          ListTile(
            title: const Text('高级筛选'),
            subtitle: const Text('同一项多选，跨项目组合；仅使用已有元数据。'),
            trailing: TextButton(
              onPressed: () => setState(() {
                _categories.clear();
                _countries.clear();
                _genres.clear();
                _decades.clear();
                _unknownCategory = _unknownCountry = _unknownGenre =
                    _unknownYear = false;
              }),
              child: const Text('重置'),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                _section(
                  '类别',
                  MediaCategory.values,
                  _categories,
                  (x) => x.label,
                  _unknownCategory,
                  (v) => _unknownCategory = v,
                  '未分类',
                ),
                _section(
                  '制作国家或地区',
                  {...widget.countries, ..._countries},
                  _countries,
                  mediaCountryLabel,
                  _unknownCountry,
                  (v) => _unknownCountry = v,
                  '未知',
                ),
                _section(
                  '题材',
                  {...widget.genres, ..._genres},
                  _genres,
                  (x) => x,
                  _unknownGenre,
                  (v) => _unknownGenre = v,
                  '未知',
                ),
                _section(
                  '年代',
                  {...widget.decades, ..._decades},
                  _decades,
                  (x) => '$x 年代',
                  _unknownYear,
                  (v) => _unknownYear = v,
                  '年份未知',
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () => Navigator.of(context).pop(
                  MediaFacetFilter(
                    categories: Set.unmodifiable(_categories),
                    countries: Set.unmodifiable(_countries),
                    genres: Set.unmodifiable(_genres),
                    decades: Set.unmodifiable(_decades),
                    unknownCategory: _unknownCategory,
                    unknownCountry: _unknownCountry,
                    unknownGenre: _unknownGenre,
                    unknownYear: _unknownYear,
                  ),
                ),
                child: const Text('应用筛选'),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
