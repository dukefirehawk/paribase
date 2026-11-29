/// A Dart client of the Senangin server: its Firebase Auth–compatible API
/// and its Firebase Realtime Database–compatible API.
library;

export 'src/auth.dart'
    show
        ActionCodeInfo,
        MemorySessionStorage,
        ProviderSignIn,
        SenanginAuth,
        SenanginUser,
        Session,
        SessionStorage;
export 'src/database.dart'
    show
        DatabaseEvent,
        DatabaseReference,
        Query,
        SenanginDatabase,
        ServerValue,
        StreamTransport,
        Transaction,
        ValueWithETag;
export 'src/errors.dart';
export 'src/senangin.dart';
