import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/services/logging_service.dart';
import '../models/ai_config.dart';
import '../models/ai_provider_type.dart';
import '../services/ai_service.dart';
import '../services/ollama_service.dart';
import '../services/api_key_service.dart';
import '../services/web_ai_service.dart';

/// Manages the active AI provider, configuration, and availability state.
class AiProviderNotifier extends ChangeNotifier {
  static const _configKey = 'ai_config';
  static const _apiKeyStorageKey = 'ai_api_key';
  static const _legacyApiKeyKey = 'ai_api_key'; // SharedPreferences key (legacy)

  final LoggingService _log;
  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();

  AiConfig _config = const AiConfig(providerType: AiProviderType.ollama);
  AiConfig get config => _config;

  bool _ollamaAvailable = false;
  bool get ollamaAvailable => _ollamaAvailable;

  List<String> _ollamaModels = [];
  List<String> get ollamaModels => _ollamaModels;

  List<String> _apiModels = [];
  List<String> get apiModels => _apiModels;

  bool _testing = false;
  bool get testing => _testing;

  String? _testResult;
  String? get testResult => _testResult;

  // ── Provider instances ──
  late final OllamaService _ollamaService;
  late final ApiKeyService _apiKeyService;
  late final WebAiService _webAiService;

  AiProviderNotifier({required LoggingService log}) : _log = log {
    _ollamaService = OllamaService(log: log, config: _config);
    _apiKeyService = ApiKeyService(log: log, config: _config);
    _webAiService = WebAiService(log: log);
  }

  /// Returns the currently active AI service.
  AiService get activeService {
    switch (_config.providerType) {
      case AiProviderType.ollama:
        return _ollamaService;
      case AiProviderType.apiKey:
        return _apiKeyService;
      case AiProviderType.webBased:
        return _webAiService;
    }
  }

  /// Load configuration from disk.
  Future<void> loadConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.getString(_configKey);
      if (jsonStr != null) {
        _config = AiConfig.fromJson(
          jsonDecode(jsonStr) as Map<String, dynamic>,
        );
      }

      // Load API key from secure storage
      String? apiKey = await _secureStorage.read(key: _apiKeyStorageKey);

      // One-time migration: move plaintext key from SharedPreferences → secure storage
      if (apiKey == null) {
        final legacyKey = prefs.getString(_legacyApiKeyKey);
        if (legacyKey != null && legacyKey.isNotEmpty) {
          _log.info('AiProvider', 'Migrating API key from plaintext to secure storage...');
          await _secureStorage.write(key: _apiKeyStorageKey, value: legacyKey);
          await prefs.remove(_legacyApiKeyKey);
          apiKey = legacyKey;
        }
      }

      if (apiKey != null) {
        _config = _config.copyWith(apiKey: apiKey);
      }

      _ollamaService.updateConfig(_config);
      _apiKeyService.updateConfig(_config, apiKey: apiKey);
      notifyListeners();

      // Auto-detect Ollama availability
      _checkOllamaAvailability();
      // Auto-fetch API models if configured
      refreshApiModels();
    } catch (e) {
      _log.error('AiProvider', 'Failed to load AI config: $e');
    }
  }

  /// Save configuration to disk.
  Future<void> _saveConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_configKey, jsonEncode(_config.toJson()));

      // API key stored in encrypted secure storage
      if (_config.apiKey != null && _config.apiKey!.isNotEmpty) {
        await _secureStorage.write(key: _apiKeyStorageKey, value: _config.apiKey!);
      }
    } catch (e) {
      _log.error('AiProvider', 'Failed to save AI config: $e');
    }
  }

  /// Switch the active provider.
  Future<void> setProvider(AiProviderType type) async {
    _config = _config.copyWith(providerType: type);
    _ollamaService.updateConfig(_config);
    _apiKeyService.updateConfig(_config);
    await _saveConfig();
    _testResult = null;
    if (type == AiProviderType.apiKey) {
      refreshApiModels();
    }
    notifyListeners();
  }

  /// Update Ollama settings.
  Future<void> updateOllamaConfig({
    String? host,
    int? port,
    String? model,
  }) async {
    _config = _config.copyWith(
      ollamaHost: host,
      ollamaPort: port,
      ollamaModel: model,
    );
    _ollamaService.updateConfig(_config);
    await _saveConfig();
    notifyListeners();
  }

  /// Update API Key settings.
  Future<void> updateApiKeyConfig({
    String? apiKey,
    String? endpoint,
    String? model,
  }) async {
    _config = _config.copyWith(
      apiKey: apiKey,
      apiEndpoint: endpoint,
      apiModel: model,
    );
    _apiKeyService.updateConfig(_config, apiKey: apiKey);
    await _saveConfig();
    notifyListeners();
  }

  /// Check Ollama availability and refresh models.
  Future<void> _checkOllamaAvailability() async {
    _ollamaAvailable = await _ollamaService.isAvailable();
    if (_ollamaAvailable) {
      _ollamaModels = await _ollamaService.listModels();
      _log.info(
        'AiProvider',
        'Ollama available — ${_ollamaModels.length} models found',
      );
    } else {
      _ollamaModels = [];
    }
    notifyListeners();
  }

  /// Manually refresh Ollama models.
  Future<void> refreshOllamaModels() async {
    await _checkOllamaAvailability();
  }

  /// Manually refresh API models.
  Future<void> refreshApiModels() async {
    _apiModels = await _apiKeyService.listModels();
    notifyListeners();
  }

  /// Update Ollama models directory path.
  Future<void> updateOllamaModelsPath(String? path) async {
    _config = _config.copyWith(ollamaModelsPath: path ?? '');
    await _saveConfig();
    notifyListeners();
  }

  Future<bool>? _startingOllama;

  Future<bool> ensureOllamaRunning() {
    if (_config.providerType != AiProviderType.ollama) return Future.value(true);
    return _startingOllama ??= _startOllama().whenComplete(
      () => _startingOllama = null,
    );
  }

  Future<bool> _startOllama() async {
    if (await _ollamaService.isAvailable()) return true;
    if (!{'localhost', '127.0.0.1', '::1'}.contains(_config.ollamaHost.toLowerCase())) {
      return false;
    }

    _log.info('AiProvider', 'Ollama is offline. Attempting to start automatically...');
    try {
      final directory = Platform.environment['LOCALAPPDATA'];
      final root = '$directory\\Programs\\Ollama';
      final app = File('$root\\ollama app.exe');
      final cli = File('$root\\ollama.exe');
      final models = _config.ollamaModelsPath?.trim() ?? '';
      if (Platform.isWindows && directory != null && await app.exists() &&
          models.isEmpty && _config.ollamaPort == 11434) {
        // The tray app reads the user's model directory. The CLI without
        // "serve" only prints help and exits.
        await Process.start(app.path, [], mode: ProcessStartMode.detached);
      } else if (Platform.isMacOS) {
        await Process.start('open', ['-a', 'Ollama']);
      } else {
        final bundled = Platform.isWindows && directory != null && await cli.exists();
        await Process.start(bundled ? cli.path : 'ollama', ['serve'],
          environment: {
            if (models.isNotEmpty) 'OLLAMA_MODELS': models,
            'OLLAMA_HOST': '127.0.0.1:${_config.ollamaPort}',
          },
          mode: ProcessStartMode.detached,
        );
      }

      final elapsed = Stopwatch()..start();
      while (elapsed.elapsed < const Duration(seconds: 20)) {
        await Future.delayed(const Duration(milliseconds: 500));
        if (await _ollamaService.isAvailable()) {
          _log.info('AiProvider', 'Ollama started successfully.');
          await _checkOllamaAvailability();
          return true;
        }
      }
      _log.warn('AiProvider', 'Ollama did not become available within 20s.');
    } catch (e) {
      _log.error('AiProvider', 'Failed to start Ollama: $e');
    }
    
    return false;
  }

  /// Test the active provider — for Ollama, also verifies the model exists.
  Future<void> testConnection() async {
    _testing = true;
    _testResult = null;
    notifyListeners();

    try {
      final available = await activeService.isAvailable();
      if (!available) {
        _testResult = '❌ Provider not reachable';
      } else if (_config.providerType == AiProviderType.ollama) {
        // Verify the configured model actually exists
        final models = await _ollamaService.listModels();
        final configuredModel = _config.ollamaModel;
        final modelExists = models.any((m) =>
          m == configuredModel || m.startsWith('$configuredModel:'));
        if (models.isEmpty) {
          _testResult = '⚠️ Ollama is running but no models found.\n'
              'Check your Models Directory setting or pull a model.';
        } else if (!modelExists) {
          _testResult = '⚠️ Ollama is running but model "$configuredModel" not found.\n'
              'Available: ${models.take(5).join(", ")}';
        } else {
          _testResult = '✅ Connected — ${activeService.providerName}';
        }
      } else {
        _testResult = '✅ Connected — ${activeService.providerName}';
      }
    } catch (e) {
      _testResult = '❌ Error: $e';
    }

    _testing = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _ollamaService.dispose();
    _apiKeyService.dispose();
    _webAiService.dispose();
    super.dispose();
  }
}
