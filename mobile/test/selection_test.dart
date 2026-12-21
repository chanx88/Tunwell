import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tunwell_mobile/models.dart';
import 'package:tunwell_mobile/services/settings_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('备份范围模型', () {
    test('BackupScope 解析与持久化值', () {
      expect(BackupScope.all.wire, 'all');
      expect(BackupScope.selected.wire, 'selected');
      expect(BackupScope.parse('selected'), BackupScope.selected);
      expect(BackupScope.parse('all'), BackupScope.all);
      expect(BackupScope.parse(null), BackupScope.all);
      expect(BackupScope.parse('unknown'), BackupScope.all);
    });

    test('默认备份全部，未勾选时 hasSelection 为 false', () {
      final s = AppSettings();
      expect(s.backupScope, BackupScope.all);
      expect(s.onlySelected, isFalse);
      expect(s.selectedAlbumIds, isEmpty);
      expect(s.selectedAssetIds, isEmpty);
      expect(s.hasSelection, isFalse);
    });

    test('copyWith 可切换为仅勾选并保留勾选列表', () {
      final s = AppSettings().copyWith(
        backupScope: BackupScope.selected,
        selectedAlbumIds: ['album-1'],
        selectedAssetIds: ['asset-1', 'asset-2'],
      );
      expect(s.onlySelected, isTrue);
      expect(s.hasSelection, isTrue);
      expect(s.selectedAlbumIds, ['album-1']);
      expect(s.selectedAssetIds, ['asset-1', 'asset-2']);

      final again = s.copyWith(autoBackup: true);
      expect(again.backupScope, BackupScope.selected);
      expect(again.selectedAlbumIds, ['album-1']);
      expect(again.selectedAssetIds, ['asset-1', 'asset-2']);
    });
  });

  group('备份范围持久化', () {
    test('旧版本配置（没有范围字段）默认备份全部', () async {
      SharedPreferences.setMockInitialValues({'primary_url': 'http://192.168.1.5:9527'});
      final store = await SettingsStore.load();
      expect(store.settings.backupScope, BackupScope.all);
      expect(store.settings.selectedAlbumIds, isEmpty);
      expect(store.settings.selectedAssetIds, isEmpty);
    });

    test('保存仅勾选范围后重新加载保持一致', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.load();
      await store.update(store.settings.copyWith(
        backupScope: BackupScope.selected,
        selectedAlbumIds: ['album-camera', 'album-wx'],
        selectedAssetIds: ['a1', 'a2', 'a3'],
      ));

      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.backupScope, BackupScope.selected);
      expect(reloaded.settings.selectedAlbumIds, ['album-camera', 'album-wx']);
      expect(reloaded.settings.selectedAssetIds, ['a1', 'a2', 'a3']);
      expect(reloaded.settings.onlySelected, isTrue);
      expect(reloaded.settings.hasSelection, isTrue);
    });

    test('切回备份全部后不再使用勾选范围', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.load();
      await store.update(store.settings.copyWith(
        backupScope: BackupScope.selected,
        selectedAssetIds: ['a1'],
      ));
      await store.update(store.settings.copyWith(backupScope: BackupScope.all));

      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.backupScope, BackupScope.all);
      expect(reloaded.settings.onlySelected, isFalse);
      // 勾选记录保留，方便用户再次切回「仅勾选」
      expect(reloaded.settings.selectedAssetIds, ['a1']);
    });

    test('勾选记录损坏时视为未勾选而不影响启动', () async {
      SharedPreferences.setMockInitialValues({
        'backup_scope': 'selected',
        'selected_album_ids': '{bad json',
        'selected_asset_ids': '["a1"]',
      });
      final store = await SettingsStore.load();
      expect(store.settings.backupScope, BackupScope.selected);
      expect(store.settings.selectedAlbumIds, isEmpty);
      expect(store.settings.selectedAssetIds, ['a1']);
    });
  });
}
