#include "replica_link.hpp"

#include <cstdint>
#include <exception>
#include <iostream>
#include <memory>
#include <vector>

#include "client.hpp"
#include "commands.hpp"
#include "net.hpp"
#include "replication.hpp"
#include "resp.hpp"
#include "resp_reader.hpp"

namespace {

/**
 * From here on the master streams its writes. We apply them without replying,
 * except to GETACK, which asks how many bytes we've processed so far.
 */
void followMaster(Client& master, RespReader& reader, Commands& commands) {
    std::int64_t processed = 0;
    while (true) {
        std::int64_t before = reader.bytesRead();
        std::optional<Args> command = reader.readCommand();
        if (!command) {
            return;
        }
        if (Replication::isGetAck(*command)) {
            // The answer leaves out this GETACK itself, which is still being processed.
            master.send(resp::bulkArray({"REPLCONF", "ACK", std::to_string(processed)}));
        } else if (!command->empty()) {
            commands.executeFromMaster(master, *command);
        }
        processed += reader.bytesRead() - before;
    }
}

}  // namespace

void runReplicaLink(const std::string& masterHost, int masterPort, int ourPort, Commands& commands) {
    try {
        int fd = connectTo(masterHost, masterPort);
        auto master = std::make_shared<Client>(fd, true);  // owns fd from here on
        RespReader reader(fd);

        // Each step waits for the master's answer before moving on.
        master->send(resp::bulkArray({"PING"}));
        reader.readLine();
        master->send(resp::bulkArray({"REPLCONF", "listening-port", std::to_string(ourPort)}));
        reader.readLine();
        master->send(resp::bulkArray({"REPLCONF", "capa", "psync2"}));
        reader.readLine();
        master->send(resp::bulkArray({"PSYNC", "?", "-1"}));
        reader.readLine();  // +FULLRESYNC <id> <offset>
        // Anything after the snapshot stays buffered in the reader for followMaster.
        commands.loadSnapshot(reader.readSnapshot());

        followMaster(*master, reader, commands);
    } catch (const std::exception& e) {
        std::cout << "Lost the connection to the master: " << e.what() << std::endl;
    }
}
