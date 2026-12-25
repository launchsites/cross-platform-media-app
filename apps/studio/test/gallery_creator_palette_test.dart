import "package:flutter/widgets.dart";
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/main.dart';
import 'package:studio_database/studio_database.dart';

void main() {
  testWidgets('gallery reserves distinct colours across growth and reloads', (
    tester,
  ) async {
    final db = StudioDatabase.open(':memory:');
    addTearDown(db.close);
    var palette = GalleryCreatorPalette();
    final colors = List.generate(
      13,
      (i) => palette.color('creator-$i', database: db),
    );
    expect(colors.take(12).toSet(), hasLength(12));
    expect(colors.toSet(), hasLength(12));
    expect(colors[0].b, greaterThan(colors[0].r));
    expect(colors[1].r, greaterThan(colors[1].g));
    expect(colors[2].g, greaterThan(colors[2].b));
    await tester.pumpWidget(const SizedBox());
    palette = GalleryCreatorPalette();
    for (var i = 12; i >= 0; i--) {
      expect(palette.color(' CREATOR-$i ', database: db), colors[i]);
    }
    expect(
      palette.color('creator-2', database: db, destination: 'other'),
      colors.first,
    );
    await tester.pumpWidget(const SizedBox());
  });
}
