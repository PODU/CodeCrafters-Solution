//! Accepts TCP connections and serves HTTP requests on them, one OS thread per connection.

use std::io::{self, BufReader, BufWriter};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use crate::request::{ReadError, Request};
use crate::response::Response;
use crate::routes::Routes;

/// How long a kept-alive connection may sit idle before we close it.
const IDLE_TIMEOUT: Duration = Duration::from_secs(30);

pub fn serve(port: u16, routes: Routes) -> io::Result<()> {
    // The tester restarts the program often. Without SO_REUSEADDR, binding can
    // fail while the previous run's sockets are still winding down. std sets it
    // for us on Unix before binding. It doesn't on Windows, where the option
    // would instead let another process bind the same port while we hold it.
    let listener = TcpListener::bind(("0.0.0.0", port))?;
    println!("Listening on port {port}");
    let routes = Arc::new(routes);
    loop {
        let (stream, _) = listener.accept()?;
        let routes = Arc::clone(&routes);
        thread::spawn(move || handle_connection(&stream, &routes));
    }
}

fn handle_connection(stream: &TcpStream, routes: &Routes) {
    // An error here is either the idle timeout (nothing came in for a while, so
    // let the connection go) or the client going away mid-request or mid-response.
    // Either way there's nobody to tell.
    let _ = serve_requests(stream, routes);
}

fn serve_requests(stream: &TcpStream, routes: &Routes) -> io::Result<()> {
    stream.set_read_timeout(Some(IDLE_TIMEOUT))?;
    let mut input = BufReader::new(stream);
    let mut output = BufWriter::new(stream);
    loop {
        let request = match Request::read(&mut input) {
            Ok(Some(request)) => request,
            Ok(None) => return Ok(()), // the client hung up
            Err(ReadError::Bad(status)) => {
                return Response::new(status).header("Connection", "close").write_to(&mut output, true);
            }
            Err(ReadError::Io(e)) => return Err(e),
        };

        let keep_alive = request.keep_alive();
        let handled = routes.handle(&request).and_then(|response| {
            if response.has_body() && Routes::accepts_gzip(&request) {
                response.gzip()
            } else {
                Ok(response)
            }
        });
        let mut response = handled.unwrap_or_else(|e| {
            eprintln!("Error handling {} {}: {e}", request.method, request.target);
            Response::new(500)
        });
        if !keep_alive {
            response = response.header("Connection", "close");
        } else if request.version == "HTTP/1.0" {
            response = response.header("Connection", "keep-alive"); // 1.0 clients need to be told it stays open
        }
        response.write_to(&mut output, request.method != "HEAD")?;
        if !keep_alive {
            return Ok(());
        }
    }
}
