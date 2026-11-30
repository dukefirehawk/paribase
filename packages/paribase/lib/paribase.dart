/// A Dart client of the PariBase server: its Firebase Auth–compatible API
/// and its Firebase Realtime Database–compatible API.
library;

export 'src/auth.dart'
    show
        ActionCodeInfo,
        MemorySessionStorage,
        ProviderSignIn,
        ParibaseAuth,
        ParibaseUser,
        Session,
        SessionStorage;
export 'src/database.dart'
    show
        DatabaseEvent,
        DatabaseReference,
        Query,
        ParibaseDatabase,
        ServerValue,
        StreamTransport,
        Transaction,
        ValueWithETag;
export 'src/errors.dart';
export 'src/paribase.dart';
