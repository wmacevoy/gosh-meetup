# wake.py: the gosh meetup's waker, an AWS Lambda behind a function URL (bin/meetup wake-setup).
#
# EC2 has no wake-on-LAN: a stopped server answers nothing. So `bin/meetup PROFILE touch`, when the
# meetup does not answer, POSTs here with the secret in the header X-Meetup-Wake, needing no AWS
# login. This starts the server INSTANCE_ID if it is stopped, waits for it to run, and writes
# its name's AAAA and A records if it has a name (its IPv4 address is a new one at each start), as
# `bin/meetup start` does. Its role may do only that, and only from inside this function
# (bin/meetup, wake_policy; `bin/meetup PROFILE wake-check` checks it).
#
# Answers JSON: {"state": ..., "ipv6": ..., "ipv4": ...}. 401 without the secret; 404 when the
# server is gone (made again by `up`: run `wake-setup` again); 409 while the server is stopping
# (it cannot be started until it has stopped: ask again).
#
# Environment: SECRET_SHA256 (hex SHA-256 of the secret; the secret itself is not here),
# INSTANCE_ID, and DNS_NAME, DNS_ZONE (hosted zone id) when the server has a name.
import hashlib, hmac, json, os
import boto3
from botocore.exceptions import ClientError

ec2 = boto3.client("ec2")


def answer(code, body):
    return {"statusCode": code, "headers": {"content-type": "application/json"},
            "body": json.dumps(body)}


def server():
    try:
        r = ec2.describe_instances(InstanceIds=[os.environ["INSTANCE_ID"]])
    except ClientError as e:
        if e.response["Error"]["Code"] in ("InvalidInstanceID.NotFound", "InvalidInstanceID.Malformed"):
            return None
        raise
    for res in r["Reservations"]:
        for i in res["Instances"]:
            if i["State"]["Name"] in ("pending", "running", "stopping", "stopped"):
                return i
    return None


def addresses(i):
    v6 = next((a["Ipv6Address"] for n in i.get("NetworkInterfaces", [])
               for a in n.get("Ipv6Addresses", [])), None)
    return v6, i.get("PublicIpAddress")


def dns(v6, v4):
    name, zone = os.environ.get("DNS_NAME"), os.environ.get("DNS_ZONE")
    if not name or not zone:
        return
    changes = []
    if v6:
        changes.append(("AAAA", 300, v6))
    if v4:
        changes.append(("A", 60, v4))
    if changes:
        boto3.client("route53").change_resource_record_sets(HostedZoneId=zone, ChangeBatch={
            "Comment": "gosh meetup (wake.py)",
            "Changes": [{"Action": "UPSERT", "ResourceRecordSet": {
                "Name": name + ".", "Type": t, "TTL": ttl, "ResourceRecords": [{"Value": a}]}}
                for t, ttl, a in changes]})


def handler(event, context):
    if event.get("requestContext", {}).get("http", {}).get("method") != "POST":
        return answer(405, {"error": "POST only"})
    got = (event.get("headers") or {}).get("x-meetup-wake", "")
    if not hmac.compare_digest(hashlib.sha256(got.encode()).hexdigest(),
                               os.environ["SECRET_SHA256"]):
        return answer(401, {"error": "no"})
    i = server()
    if i is None:
        return answer(404, {"error": "no server"})
    iid, state = i["InstanceId"], i["State"]["Name"]
    if state == "stopping":
        return answer(409, {"state": state})
    if state == "stopped":
        ec2.start_instances(InstanceIds=[iid])
        state = "pending"
    if state == "pending":
        ec2.get_waiter("instance_running").wait(
            InstanceIds=[iid], WaiterConfig={"Delay": 3, "MaxAttempts": 15})
        i = ec2.describe_instances(InstanceIds=[iid])["Reservations"][0]["Instances"][0]
        state = i["State"]["Name"]
    v6, v4 = addresses(i)
    if state == "running":
        dns(v6, v4)
    return answer(200, {"state": state, "ipv6": v6, "ipv4": v4})
