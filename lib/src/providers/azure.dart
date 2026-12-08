import '../catalog/model_info.dart';
import '../core/errors.dart';
import 'openai.dart';
import 'provider.dart';

/// Azure OpenAI (Azure AI Foundry) with your resource's key: everything
/// [OpenAIProvider] does, on your own Azure deployments.
///
/// ```dart
/// final ai = OmniAI(azureKey: '…', azureEndpoint: 'https://my-resource.openai.azure.com');
/// await ai.ask('Hi', model: 'azure:my-gpt-deployment');   // a deployment name
/// ```
///
/// Model ids are your deployment names. Uses Azure's v1 API
/// (`/openai/v1`), so no `api-version` is needed. A Microsoft Entra token
/// works instead of a key: pass it as `Bearer eyJ…`.
class AzureOpenAIProvider extends OpenAIProvider implements HasEndpoint {
  AzureOpenAIProvider({super.apiKey, String endpoint = '', super.useResponsesApi, super.headers, super.httpClient})
      : super(id: 'azure', name: 'Azure OpenAI', baseUrl: _base(endpoint));

  static String _base(String endpoint) {
    var e = endpoint.trim();
    while (e.endsWith('/')) {
      e = e.substring(0, e.length - 1);
    }
    if (e.isEmpty) return '';
    if (!e.startsWith('http')) e = 'https://$e.openai.azure.com';
    return e.endsWith('/openai/v1') ? e : '$e/openai/v1';
  }

  @override
  String get endpoint => baseUrl.endsWith('/openai/v1') ? baseUrl.substring(0, baseUrl.length - 10) : baseUrl;
  @override
  set endpoint(String value) => baseUrl = _base(value);
  @override
  String get endpointLabel => 'Endpoint';
  @override
  String get endpointHint => 'https://my-resource.openai.azure.com';

  @override
  String get apiKeyUrl => 'https://portal.azure.com/#view/Microsoft_Azure_ProjectOxford/CognitiveServicesHub/~/OpenAI';
  @override
  String get docsUrl => 'https://learn.microsoft.com/azure/ai-foundry/openai/';
  @override
  String get modelsDevId => 'azure';
  @override
  bool get isConfigured => super.isConfigured && baseUrl.isNotEmpty;

  /// Deployment names are yours, so there are no defaults.
  @override
  Map<ModelType, String> get defaultModels => const {};

  @override
  Map<String, String> authHeaders() {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    if (baseUrl.isEmpty) throw AiException('Set your Azure OpenAI endpoint first.', provider: id);
    return {
      if (key.startsWith('Bearer ')) 'Authorization': key else 'api-key': key,
      ...headers,
    };
  }
}
