# Setup Security

```bash
curl -X PUT -H "Authorization: Bearer <admin key>" "$B/.settings/rules.json" -d '{
  "rules": {
    "users": {
      "$uid": {
        ".read":  "auth != null && auth.uid == $uid",
        ".write": "auth != null && auth.uid == $uid"
      }
    },
    "posts": {
      ".read":  "auth != null",
      ".write": "auth.token.role == \"editor\""
    }
  }
}'
```
