/// Build-time settings, read from `--dart-define-from-file=config.local.json`.
///
/// Every value is optional. A blank one uses a public default, except the WalletConnect project id,
/// which has none: without it nobody can sign in, and the sign-in screen says so.
abstract final class AppConfig {
  /// Keep in step with pubspec.yaml and webos/meta/appinfo.json.
  static const version = '1.0.0';

  static const walletProjectId = String.fromEnvironment('WALLETCONNECT_PROJECT_ID');

  static const _appUrl = String.fromEnvironment('WALLET_APP_URL');
  static const walletAppUrl = _appUrl == '' ? 'https://haven.video' : _appUrl;

  static const _arkiv = String.fromEnvironment('ARKIV_ENDPOINT_URL');
  static const arkivEndpoint =
      _arkiv == '' ? 'https://rpc.rabdi.db-chain.testnet.arkiv.network' : _arkiv;

  static const arkivApiKey = String.fromEnvironment('ARKIV_API_KEY');

  static const _canister = String.fromEnvironment('HAVEN_AOL_CANISTER_ID');
  static const canisterId = _canister == '' ? '3gzy3-kaaaa-aaaan-q6y6q-cai' : _canister;

  static const _icHost = String.fromEnvironment('HAVEN_AOL_IC_HOST');
  static const icHost = _icHost == '' ? 'https://ic0.app' : _icHost;

  static const _ethereum = String.fromEnvironment('RPC_ETHEREUM');
  static const rpcEthereum =
      _ethereum == '' ? 'https://ethereum-rpc.publicnode.com' : _ethereum;

  static const _base = String.fromEnvironment('RPC_BASE');
  static const rpcBase = _base == '' ? 'https://base-rpc.publicnode.com' : _base;

  static const _arbitrum = String.fromEnvironment('RPC_ARBITRUM');
  static const rpcArbitrum =
      _arbitrum == '' ? 'https://arbitrum-one-rpc.publicnode.com' : _arbitrum;

  static const _optimism = String.fromEnvironment('RPC_OPTIMISM');
  static const rpcOptimism =
      _optimism == '' ? 'https://optimism-rpc.publicnode.com' : _optimism;

  static const _sepolia = String.fromEnvironment('RPC_SEPOLIA');
  static const rpcSepolia =
      _sepolia == '' ? 'https://ethereum-sepolia-rpc.publicnode.com' : _sepolia;

  static bool get canSignIn => walletProjectId.isNotEmpty;
}
