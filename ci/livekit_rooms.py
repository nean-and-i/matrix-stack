#!/usr/bin/env python3
"""Prints the names of LiveKit's open rooms (RoomService.ListRooms on the local API).

    livekit_rooms.py <api key> <api secret> [http://127.0.0.1:7880]
"""
import base64
import hashlib
import hmac
import json
import sys
import time
import urllib.request


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def admin_token(key, secret):
    head = b64(json.dumps({"alg": "HS256", "typ": "JWT"}).encode())
    now = int(time.time())
    body = b64(json.dumps({"iss": key, "nbf": now - 10, "exp": now + 300,
                           "video": {"roomList": True, "roomAdmin": True}}).encode())
    sig = b64(hmac.new(secret.encode(), head + b"." + body, hashlib.sha256).digest())
    return (head + b"." + body + b"." + sig).decode()


def main():
    key, secret = sys.argv[1], sys.argv[2]
    url = (sys.argv[3] if len(sys.argv) > 3 else "http://127.0.0.1:7880") + "/twirp/livekit.RoomService/ListRooms"
    req = urllib.request.Request(url, data=b"{}", method="POST", headers={
        "Content-Type": "application/json", "Authorization": "Bearer " + admin_token(key, secret)})
    with urllib.request.urlopen(req, timeout=10) as r:
        for room in json.load(r).get("rooms", []):
            print(room["name"])


if __name__ == "__main__":
    main()
