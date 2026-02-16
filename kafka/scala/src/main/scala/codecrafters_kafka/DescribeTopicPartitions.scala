package codecrafters_kafka

// DescribeTopicPartitions, key 75, v0.
object DescribeTopicPartitions:
  private val NoError = 0
  private val UnknownTopicOrPartition = 3
  private val NoTopicId = new Array[Byte](16)

  def respond(request: Request, metadata: ClusterMetadata): Array[Byte] =
    val body = request.body
    val names = body.compactArray {
      val name = body.compactString().getOrElse("")
      body.skipTaggedFields()
      name
    }.sorted // the response lists topics alphabetically
    // Ignoring the partition limit and cursor; everything goes in one page.

    val response = WireWriter().int32(0) // throttle_time_ms
    response.compactArray(names)(name => writeTopic(response, name, metadata.topicNamed(name)))
    response
      .int8(-1) // next_cursor: null, since there's no next page
      .emptyTaggedFields()
      .toByteArray

  private def writeTopic(response: WireWriter, name: String, topic: Option[ClusterMetadata.Topic]): Unit =
    response
      .int16(if topic.isEmpty then UnknownTopicOrPartition else NoError)
      .compactString(name)
      .uuid(topic.fold(NoTopicId)(_.id))
      .bool(false) // is_internal
    response.compactArray(topic.fold(Vector.empty[ClusterMetadata.Partition])(_.partitions)) { partition =>
      response
        .int16(NoError)
        .int32(partition.index)
        .int32(partition.leader)
        .int32(partition.leaderEpoch)
        .compactInt32Array(partition.replicas)
        .compactInt32Array(partition.inSyncReplicas)
        .compactInt32Array(Nil) // eligible leader replicas
        .compactInt32Array(Nil) // last known eligible leader replicas
        .compactInt32Array(Nil) // offline replicas
        .emptyTaggedFields()
    }
    response
      .int32(0) // topic_authorized_operations
      .emptyTaggedFields()
