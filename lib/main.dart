// Default entry point always uses live data, including debug builds.
import 'bootstrap.dart';

Future<void> main() => bootstrap(AppMode.live);
