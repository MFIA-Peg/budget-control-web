(function () {
  'use strict';

  const workerUrl = new URL('./pricing-excel-worker.js?v=2', document.currentScript.src);
  const libraryUrl = new URL('./vendor/exceljs-4.4.0.min.js', document.currentScript.src);
  const fileLimit = 20 * 1024 * 1024;
  const timeout = 20000;

  const exportTimeout = 45000;
  const backgroundExportRows = 1000;
  let exportTail = Promise.resolve();
  let pending;
  let libraryLoad;

  function loadLibrary() {
    if (window.ExcelJS?.Workbook) return Promise.resolve(window.ExcelJS);
    if (libraryLoad) return libraryLoad;
    libraryLoad = new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.src = libraryUrl.href;
      const timer = setTimeout(failed, timeout);
      function failed() {
        clearTimeout(timer);
        script.remove();
        reject(new Error('The Excel library could not be loaded. Try again.'));
      }
      script.onerror = failed;
      script.onload = () => {
        if (!window.ExcelJS?.Workbook) { failed(); return; }
        clearTimeout(timer);
        resolve(window.ExcelJS);
      };
      document.head.append(script);
    }).catch(error => {
      libraryLoad = undefined;
      throw error;
    });
    return libraryLoad;
  }

  function cancel() {
    pending?.abort();
    pending = undefined;
  }

  async function read(file) {
    cancel();
    if (!file || !/\.xlsx$/i.test(file.name) || !file.size || file.size > fileLimit) {
      throw new Error('Choose a non-empty .xlsx workbook up to 20 MB.');
    }
    const request = new AbortController();
    pending = request;
    try {
      const [bytes, {Workbook}] = await Promise.all([file.arrayBuffer(), loadLibrary()]);
      request.signal.throwIfAborted();
      const model = await new Promise((resolve, reject) => {
        const worker = new Worker(workerUrl);
        const stop = () => finish(reject, request.signal.reason);
        const timer = setTimeout(() => finish(reject, new Error('Reading this workbook took too long. Split it into smaller files.')), timeout);
        function finish(done, value) {
          request.signal.removeEventListener('abort', stop);
          clearTimeout(timer);
          worker.terminate();
          done(value);
        }
        request.signal.addEventListener('abort', stop, {once: true});
        worker.onmessage = ({data}) => data.error ? finish(reject, new Error(data.error)) : finish(resolve, data.model);
        worker.onerror = () => finish(reject, new Error('The workbook reader could not start. Refresh the page and try again.'));
        worker.onmessageerror = () => finish(reject, new Error('The workbook data could not be imported.'));
        try {
          worker.postMessage(bytes, [bytes]);
        } catch (error) {
          finish(reject, error);
        }
      });
      request.signal.throwIfAborted();
      const workbook = new Workbook();
      workbook.model = model;
      return workbook;
    } finally {
      if (pending === request) pending = undefined;
    }
  }

  function writeWorkbook(workbook) {
    const rows = workbook.worksheets.reduce((total, sheet) => total + sheet.rowCount, 0);
    if (rows < backgroundExportRows) return workbook.xlsx.writeBuffer();
    const model = workbook.model;
    const deadline = Date.now() + exportTimeout;
    const job = exportTail.then(() => new Promise((resolve, reject) => {
      const timeLeft = deadline - Date.now();
      const timeoutError = new Error('Preparing this workbook took too long. Try a smaller report.');
      if (timeLeft <= 0) { reject(timeoutError); return; }
      const worker = new Worker(workerUrl);
      const timer = setTimeout(() => finish(reject, timeoutError), timeLeft);
      function finish(done, result) {
        clearTimeout(timer);
        worker.terminate();
        done(result);
      }
      worker.onmessage = ({data}) => {
        if (data?.bytes instanceof ArrayBuffer) finish(resolve, data.bytes);
        else finish(reject, new Error(data?.error || 'The workbook could not be prepared.'));
      };
      worker.onerror = worker.onmessageerror = () => finish(reject, new Error('The workbook exporter could not start. Try again.'));
      try { worker.postMessage({action: 'write', model}); }
      catch (error) { finish(reject, error); }
    }));
    exportTail = job.catch(() => {});
    return job;
  }

  window.PricingExcelImport = {read, cancel, loadLibrary, writeWorkbook};
})();
