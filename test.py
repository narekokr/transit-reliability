from google.transit import gtfs_realtime_pb2 as gtfs

feed = gtfs.FeedMessage()
with open('data', 'rb') as f:
    feed.ParseFromString(f.read())

print(feed.header)          # feed version, timestamp
for entity in feed.entity:  # each entity = one trip update
    print(entity.trip_update.trip.trip_id, entity.trip_update.trip.route_id)