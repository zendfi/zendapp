/// How the Zend app gets a [ZiroService]. Kept out of `ziro_service.dart` so the Ziro merchant
/// app, which has no Zend app model, doesn't compile it in.
library;

import '../../../core/zend_state.dart';
import 'ziro_service.dart';

ZiroService ziroServiceFor(ZendAppModel model) =>
    ZiroService(apiClient: model.walletService.apiClient, zkLogin: model.zkLoginService);
