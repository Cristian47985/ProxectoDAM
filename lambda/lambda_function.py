import json
import os
import time
import boto3
from decimal import Decimal

s3 = boto3.client('s3')
rek = boto3.client('rekognition')
ddb = boto3.client('dynamodb')

IMAGES_BUCKET = os.environ.get('IMAGES_BUCKET')
DDB_TABLE = os.environ.get('DDB_TABLE')
TOTAL_SPACES = int(os.environ.get('TOTAL_SPACES', '50'))
PARKING_ID = os.environ.get('PARKING_ID', 'main')

def detect_vehicles_s3(bucket, key):
    resp = rek.detect_labels(Image={'S3Object': {'Bucket': bucket, 'Name': key}}, MaxLabels=50)
    count = 0
    for label in resp.get('Labels', []):
        if label.get('Name') in ['Car', 'Vehicle', 'Truck', 'Automobile']:
            instances = label.get('Instances', [])
            if instances:
                count += len(instances)
            else:
                if label.get('Confidence', 0) > 80:
                    count += 1
    return count, resp

def save_result(count, bucket, key):
    ts = int(time.time())
    percentage = round((count / TOTAL_SPACES) * 100, 2) if TOTAL_SPACES > 0 else 0.0
    item = {
        'parking_id': {'S': PARKING_ID},
        'ts': {'N': str(ts)},
        'count': {'N': str(count)},
        'percentage': {'N': str(Decimal(str(percentage)))},
        'image_bucket': {'S': bucket},
        'image_key': {'S': key}
    }
    ddb.put_item(TableName=DDB_TABLE, Item=item)
    return {
        'parking_id': PARKING_ID,
        'ts': ts,
        'count': count,
        'percentage': percentage
    }

def get_latest():
    resp = ddb.scan(TableName=DDB_TABLE, Limit=50)
    items = resp.get('Items', [])
    if not items:
        return {'message': 'no data'}
    latest = max(items, key=lambda i: int(i['ts']['N']))
    return {
        'parking_id': latest['parking_id']['S'],
        'ts': int(latest['ts']['N']),
        'count': int(latest['count']['N']),
        'percentage': float(latest['percentage']['N']),
        'image_bucket': latest.get('image_bucket', {}).get('S', ''),
        'image_key': latest.get('image_key', {}).get('S', '')
    }

def lambda_handler_s3(event):
    # triggered by S3 event
    records = event.get('Records', [])
    if not records:
        return {'status': 'no records'}

    # process first record (you can extend to all)
    rec = records[0]
    bucket = rec['s3']['bucket']['name']
    key = rec['s3']['object']['key']
    count, raw = detect_vehicles_s3(bucket, key)
    result = save_result(count, bucket, key)
    return {
        'status': 'ok',
        'result': result,
        'rekognition_raw': raw
    }

def lambda_handler_api(event):
    # called through API Gateway (GET)
    latest = get_latest()
    return {
        'statusCode': 200,
        'headers': {
            'Content-Type': 'application/json'
        },
        'body': json.dumps(latest, default=str)
    }

def handler(event, context):
    # entrypoint
    # detect S3 event vs API Gateway
    if 'Records' in event and event['Records'][0].get('eventSource') == 'aws:s3':
        return lambda_handler_s3(event)
    else:
        return lambda_handler_api(event)
