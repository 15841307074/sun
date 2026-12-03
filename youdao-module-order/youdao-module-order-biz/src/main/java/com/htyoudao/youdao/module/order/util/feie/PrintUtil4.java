package com.htyoudao.youdao.module.order.util.feie;

import jodd.util.StringUtil;
import org.apache.commons.codec.digest.DigestUtils;
import org.apache.http.client.methods.CloseableHttpResponse;
import org.apache.http.client.methods.HttpPost;
import org.apache.http.impl.client.CloseableHttpClient;
import org.springframework.util.StringUtils;

import java.io.FileOutputStream;
import java.io.IOException;
import java.io.UnsupportedEncodingException;
import java.math.BigDecimal;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;

@SuppressWarnings("static-access")
public class PrintUtil4 {
    private static final String itemInfosStart = "${itemInfosSizeStart}${itemInfosBlodStart}";
    private static final String itemInfosEnd = "${itemInfosSizeEnd}${itemInfosBlodEnd}";
    private static final String itemInfosDetailStart = "${itemInfoDetailSizeStart}${itemInfosDetailBlodStart}";
    private static final String itemInfosDetailEnd = "${itemInfoDetailSizeEnd}${itemInfosDetailBlodEnd}";
    private static final String itemInfosActivityStart = "${otherSizeStart}${otherBoldStart}";
    private static final String itemInfosActivityEnd = "${otherBoldStart}${otherBoldEnd}";
    public static void main(String[] args) {
//    ======================1.多个打印机同时打印======================================
//    List<String> list = new ArrayList<>();
//    list.add(SN);
//    list.add(SN2);
//    for (String sn : list) {
//      String method1 = p.print(sn);
//      System.out.println(method1);
//    }

//    ======================2单个打印机打印======================================
//    String result = p.print(SN2);
//    System.out.println(result);

//    p.writeFile("E:/retlog.txt", result);
//    System.out.println("返回json数据已保存至 E:/retlog.txt 文件,有需要请查看");

    }

    // =====================打印订单排版Demo==========================
    public void writeFile(String path, String content) {
        content = new SimpleDateFormat("yyyy年MM月dd日 HH时mm分ss秒").format(new Date()) + ",保存的订单日志信息为: " + content;
        FileOutputStream fos = null;
        try {
            fos = new FileOutputStream(path, true);
            fos.write(content.getBytes());
            fos.write("\r<BR>".getBytes());
        } catch (IOException e) {
            e.printStackTrace();
        } finally {
            if (fos != null) {
                try {
                    fos.flush();
                    fos.close();
                } catch (IOException e) {
                    e.printStackTrace();
                }
            }
        }
    }

    private static String signature(String USER, String UKEY, String STIME) {
        return DigestUtils.sha1Hex(USER + UKEY + STIME);
    }


    //飞鹅技术支持
    //#########################################################################################################

    //进行订单的多列排版demo，实现商品超出字数的自动换下一行对齐处理，同时保持各列进行对齐

    //排版原理是统计字符串字节数，补空格换行处理

    //58mm的机器,一行打印16个汉字,32个字母;80mm的机器,一行打印24个汉字,48个字母

    //#########################################################################################################

    //orderList为数组  b1代表名称列占用字节  b2单价列 b3数量列 b4金额列-->这里的字节数可按自己需求自由改写，详细往上看112行调用实际例子运用
    private static final int RECEIPT_LINE_WIDTH = 32;
    private static final int QUANTITY_COLUMN_END = 18;
    private static final int AMOUNT_COLUMN_END = 30;

    public static String getOrder(List<Order> orderList, int b1, int b4, int b3, int b2) {
        String orderInfo = "";
        int receiptAmountEnd = 28;
        double totals = 0.0;
        for (int i = 0; i < orderList.size(); i++) {
            if (orderList.get(i) instanceof ReceiptItem item) {
                receiptAmountEnd = AMOUNT_COLUMN_END;
                String columns = formatReceiptColumns(item.getTitle(), item.getPrice() + "份", item.getNum(),
                        item.getIsBig(), "");
                orderInfo += (i == 0 ? "" : "<BR>") + itemInfosStart + columns + itemInfosEnd + "<BR>";
                continue;
            }
            if (orderList.get(i) instanceof ReceiptDetail detail) {
                orderInfo += formatReceiptDetail(detail, receiptAmountEnd);
                continue;
            }
            String titleStart = "";
            String titleEnd = "";
            if (i > 0) {
                titleStart = orderList.get(i - 1).getTitle();
            }
            if (i < orderList.size() - 1) {
                titleEnd = orderList.get(i + 1).getTitle();
            }
            String title = orderList.get(i).getTitle();
            String num = orderList.get(i).getPrice();
            String price = orderList.get(i).getNum();
            Boolean isBig = orderList.get(i).getIsBig();
            String total = "";
            if (title.contains("@")) {
                String[] titleArr = title.split("\\@");
                title = titleArr[0];
                num = titleArr[1];
            }
            String otherStr = "";
            if (StringUtil.isNotBlank(total)) {
                total = addSpace(total, b4);
                otherStr += total;
            }

            if (StringUtil.isNotBlank(num)) {
                if (StringUtil.isNotBlank(price)) {
                    num = addSpace(num + "份", b3);
                    if (isBig) {
                        otherStr += "" + num+"" + price;
                    } else {
                        otherStr += "  " + num+"  " + price;
                    }
                } else {
                    num = addSpace(num + "份", b3);
                    if (isBig) {
                        otherStr += "       " + num;
                    } else {
                        otherStr += "         " + num;
                    }

                }
            }
            if ( StringUtil.isNotBlank(price)&&!StringUtil.isNotBlank(num)) {
                price = addSpace(price, b2);
                if (isBig) {
                    otherStr += "     " + price;
                } else {
                    otherStr += "       " + price;
                }

            }
            int tl = 0;
            try {
                tl = title.getBytes("GBK").length;
            } catch (UnsupportedEncodingException e) {
                e.printStackTrace();
            }

            int spaceNum = (tl / b1 + 1) * b1 - tl;
            if (spaceNum > 2) {
                spaceNum = spaceNum - 1;
            }
            if (tl < b1) {
                if (isBig) {
                    if (title.contains("-")||(title.contains("[")&&!title.contains("[满赠]"))){
                        title = title + "      " + otherStr;// 添加 单价 数量 总额
                    }else{
                        title = title + "<BR>      " + otherStr;// 添加 单价 数量 总额
                    }
                } else {
                    for (int k = 0; k < spaceNum; k++) {
                        title += " ";
                    }
                    title += otherStr;
                }
            } else if (tl == b1) {
                if (isBig) {
                    if (title.contains("-")||(title.contains("[")&&!title.contains("[满赠]"))){
                        title = title + "      " + otherStr;// 添加 单价 数量 总额
                    }else{
                        title = title + "<BR>       " + otherStr;// 添加 单价 数量 总额
                    }

                } else {
                    title += otherStr;
                }
            } else {
                List<String> list = getStrList(title, b1);
                String s0 = titleAddSpace(list.get(0));
                String s = s0;
                for (int k = 1; k < list.size(); k++) {
                    s += list.get(k);
                }
                try {
                    //    s = getStringByEnter(b1, s);
                } catch (Exception e) {
                    e.printStackTrace();
                }
                title += s;
                if (isBig) {
                    title = s + "              " + otherStr;// 添加 单价 数量 总额
                } else {
                    if (title.contains("-")||(title.contains("[")&&!title.contains("[满赠]"))){
                        title = s + "              " + otherStr;// 添加 单价 数量 总额
                    }else{
                        title = s + "<BR>               " + otherStr;// 添加 单价 数量 总额
                    }

                }
            }
            // 使用主商品金额的实际右边界，明细字号不同也按同一纸面列对齐。
            if (StringUtil.isNotBlank(num) && StringUtil.isNotBlank(price) && title.endsWith(price)) {
                String lastLine = title.substring(title.lastIndexOf("<BR>") < 0 ? 0 : title.lastIndexOf("<BR>") + 4);
                int width = printedWidth(lastLine) * (isBig ? 2 : 1);
                receiptAmountEnd = (width - 1) % 32 + 1;
            }
            if (title.contains("-")||(title.contains("[")&&!title.contains("[满赠]"))) {
                if (isBig) {
                    if (!titleStart.contains("-")) {
                        orderInfo += itemInfosDetailStart + " " + title.trim()+ "<BR>";
                    }
                    if (titleStart.contains("-")&&!titleEnd.contains("-")) {
                        orderInfo += " " + title.trim() + itemInfosDetailEnd+ "<BR>"+ "<BR>";
                    }
                    if (titleStart.contains("-") && titleEnd.contains("-")) {
                        orderInfo += " " + title.trim() + "<BR>";
                    }
                } else {
                    orderInfo += itemInfosDetailStart +" " + title + itemInfosDetailEnd+ "<BR>";
                }

            } else {
                if (i!=0){
                orderInfo +=  "<BR>"+ itemInfosStart + title + itemInfosEnd + "<BR>";
                }else{
                    orderInfo += itemInfosStart + title + itemInfosEnd + "<BR>";
                }
            }
        }
        return orderInfo;
    }
    /** 有明确父商品的明细行，独立开闭字号标签，避免名称补空格后触发走纸。 */
    public static final class ReceiptDetail extends Order {
        public ReceiptDetail(String name, String amount, boolean large) {
            super(name, "", amount, large);
        }
    }

    /** 主商品和加购商品的份数、金额按固定列排版。 */
    public static final class ReceiptItem extends Order {
        public ReceiptItem(String name, String quantity, String amount, boolean large) {
            super(name, quantity, amount, large);
        }
    }

    /** 按纸面宽度对齐，字号加倍时将可用字符列宽减半。 */
    public static String formatReceiptColumns(String name, String quantity, String amount, boolean large, String indent) {
        int scale = large ? 2 : 1;
        int lineWidth = RECEIPT_LINE_WIDTH / scale;
        StringBuilder text = new StringBuilder(indent);
        int used = printedWidth(indent);
        for (int offset = 0; offset < name.length();) {
            int codePoint = name.codePointAt(offset);
            String character = Character.toString(codePoint);
            int width = printedWidth(character);
            if (used + width > lineWidth) {
                text.append("<BR>").append(indent);
                used = printedWidth(indent);
            }
            text.append(character);
            used += width;
            offset += Character.charCount(codePoint);
        }

        if (!quantity.isEmpty()) {
            int quantityStart = QUANTITY_COLUMN_END / scale - printedWidth(quantity);
            used = appendReceiptColumn(text, quantity, quantityStart, used);
        }
        if (!amount.isEmpty()) {
            int amountStart = AMOUNT_COLUMN_END / scale - printedWidth(amount);
            appendReceiptColumn(text, amount, amountStart, used);
        }
        return text.toString();
    }

    private static int appendReceiptColumn(StringBuilder text, String value, int column, int used) {
        int start = Math.max(0, column);
        if (used > 0 && used >= start) {
            text.append("<BR>");
            used = 0;
        }
        text.append(" ".repeat(start - used)).append(value);
        return start + printedWidth(value);
    }

    private static int printedWidth(String text) {
        return text.getBytes(java.nio.charset.Charset.forName("GBK")).length;
    }

    private static String formatReceiptDetail(ReceiptDetail detail, int amountEnd) {
        int scale = detail.getIsBig() ? 2 : 1;
        int lineWidth = 32 / scale;
        String name = detail.getTitle().stripLeading();
        // 普通明细留一格，加价购的选项在此基础上再缩进。
        String indent = " ".repeat(1 + detail.getTitle().length() - name.length());
        StringBuilder line = new StringBuilder(itemInfosDetailStart).append(indent);
        int used = indent.length();
        int quantityStart = name.lastIndexOf('*');
        for (int offset = 0; offset < name.length();) {
            int codePoint = name.codePointAt(offset);
            String character = Character.toString(codePoint);
            int width = printedWidth(character);
            // 名称刚好到行尾时，将 *数量 整体移到续行，沿用原加价购的数量排法。
            int needed = width;
            if (offset == quantityStart && quantityStart + 1 < name.length()) {
                String quantity = name.substring(quantityStart + 1);
                if (quantity.chars().allMatch(c -> c >= '0' && c <= '9')
                        && 1 + quantity.length() <= lineWidth - indent.length()) {
                    needed = 1 + quantity.length();
                }
            }
            if (used + needed > lineWidth) {
                line.append("<BR>").append(indent);
                used = indent.length();
            }
            line.append(character);
            used += width;
            offset += Character.charCount(codePoint);
        }
        String amount = detail.getNum().trim();
        if (!amount.isEmpty()) {
            int column = Math.max(0, amountEnd / scale - amount.length());
            if (name.startsWith("-【加价购】") || used >= column) {
                line.append("<BR>");
                used = 0;
            }
            line.append(" ".repeat(column - used)).append(amount);
        }
        return line.append(itemInfosDetailEnd).append("<BR>").toString();
    }

    public static String getActivityOrder(List<Order> orderList, int b1, int b4, int b3, int b2) {
        String orderInfo = "";
        double totals = 0.0;
        for (int i = 0; i < orderList.size(); i++) {
            String titleStart = "";
            String titleEnd = "";
            if (i > 0) {
                titleStart = orderList.get(i - 1).getTitle();
            }
            if (i < orderList.size() - 1) {
                titleEnd = orderList.get(i + 1).getTitle();
            }
            String title = orderList.get(i).getTitle();
            String num = orderList.get(i).getPrice();
            String price = orderList.get(i).getNum();
            Boolean isBig = orderList.get(i).getIsBig();
            String total = "";
            if (title.contains("@")) {
                String[] titleArr = title.split("\\@");
                title = titleArr[0];
                num = titleArr[1];
            }
            String otherStr = "";
            if (StringUtil.isNotBlank(total)) {
                total = addSpace(total, b4);
                otherStr += total;
            }

            if (StringUtil.isNotBlank(num)) {
                if (StringUtil.isNotBlank(price)) {
                    num = addSpace(num + "份", b3);
                    if (isBig) {
                        otherStr += "";
                    } else {
                        otherStr += " ";
                    }
                } else {
                    num = addSpace(num + "份", b3);
                    if (isBig) {
                        otherStr += "       " ;
                    } else {
                        otherStr += "         " ;
                    }

                }
            }
            if (StringUtil.isNotBlank(num) && StringUtil.isNotBlank(price)) {
                price = addSpace(price, b2);
                if (isBig) {
                    otherStr += "  " + price;
                } else {
                    otherStr += "      " + price;
                }

            }
            int tl = 0;
            try {
                tl = title.getBytes("GBK").length;
            } catch (UnsupportedEncodingException e) {
                e.printStackTrace();
            }

            int spaceNum = (tl / b1 + 1) * b1 - tl;
            if (spaceNum > 2) {
                spaceNum = spaceNum - 1;
            }
            if (tl < b1) {
                if (isBig) {
                    if (title.contains("-")){
                        title = title + "      " + otherStr;// 添加 单价 数量 总额
                    }else{
                        title = title + "<BR>      " + otherStr;// 添加 单价 数量 总额
                    }
                } else {
                    for (int k = 0; k < spaceNum; k++) {
                        title += " ";
                    }
                    title += otherStr;
                }
            } else if (tl == b1) {
                if (isBig) {
                    if (title.contains("-")){
                        title = title + "      " + otherStr;// 添加 单价 数量 总额
                    }else{
                        title = title + "<BR>       " + otherStr;// 添加 单价 数量 总额
                    }

                } else {
                    title += otherStr;
                }
            } else {
                List<String> list = getStrList(title, b1);
                String s0 = titleAddSpace(list.get(0));
                String s = s0;
                for (int k = 1; k < list.size(); k++) {
                    s += list.get(k);
                }
                try {
                    //    s = getStringByEnter(b1, s);
                } catch (Exception e) {
                    e.printStackTrace();
                }
                title += s;
                if (isBig) {
                    title = s + "              " + otherStr;// 添加 单价 数量 总额
                } else {
                    if (title.contains("-")||title.contains("[")){
                        title = s + "              " + otherStr;// 添加 单价 数量 总额
                    }else{
                        title = s + "<BR>                " + otherStr;// 添加 单价 数量 总额
                    }

                }
            }
            if (title.contains("-")&&!price.contains("-")) {
                if (isBig) {
                    if (!titleStart.contains("-")) {
                        orderInfo += itemInfosDetailStart + " " + title.trim()+ "<BR>";
                    }
                    if (titleStart.contains("-")&&!titleEnd.contains("-")) {
                        orderInfo += " " + title.trim() + itemInfosDetailEnd+ "<BR>"+ "<BR>";
                    }
                    if (titleStart.contains("-") && titleEnd.contains("-")) {
                        orderInfo += " " + title.trim() + "<BR>";
                    }
                } else {
                    orderInfo += itemInfosDetailStart +" " + title + itemInfosDetailEnd+ "<BR>";
                }

            } else {
                orderInfo += itemInfosActivityStart + title + itemInfosActivityEnd + "<BR>";
            }
        }
        return orderInfo;
    }
    public static String titleAddSpace(String str) {
        int k = 0;
        int b = 14;
        try {
            k = str.getBytes("GBK").length;
        } catch (UnsupportedEncodingException e) {
            e.printStackTrace();
        }
        for (int i = 0; i < b - k; i++) {
            str += " ";
        }
        return str;
    }

    public static String getStringByEnter(int length, String string) throws Exception {
        for (int i = 1; i <= string.length(); i++) {
            if (string.substring(0, i).getBytes("GBK").length > length) {
                return string.substring(0, i - 1) + "<BR>" + getStringByEnter(length, string.substring(i - 1));
            }
        }
        return string;
    }

    public static String addSpace(String str, int size) {
        int len = str.length();
        if (len < size) {
            for (int i = 0; i < size - len; i++) {
                str += " ";
            }
        }
        return str;
    }

    public static Boolean isEn(String str) {
        Boolean b = false;
        try {
            b = str.getBytes("GBK").length == str.length();
        } catch (UnsupportedEncodingException e) {
            e.printStackTrace();
        }
        return b;
    }

    public static List<String> getStrList(String inputString, int length) {
        int size = inputString.length() / length;
        if (inputString.length() % length != 0) {
            size += 1;
        }
        return getStrList(inputString, length, size);
    }

    public static List<String> getStrList(String inputString, int length, int size) {
        List<String> list = new ArrayList<String>();
        for (int index = 0; index < size; index++) {
            String childStr = substring(inputString, index * length, (index + 1) * length);
            list.add(childStr);
        }
        return list;
    }

    public static String substring(String str, int f, int t) {
        if (f > str.length())
            return null;
        if (t > str.length()) {
            return str.substring(f, str.length());
        } else {
            return str.substring(f, t);
        }
    }

    public static void close(CloseableHttpResponse response, HttpPost post, CloseableHttpClient httpClient) {
        try {
            if (response != null) {
                response.close();
            }
        } catch (IOException e) {
            e.printStackTrace();
        }
        try {
            post.abort();
        } catch (Exception e) {
            e.printStackTrace();
        }
        try {
            httpClient.close();
        } catch (IOException e) {
            e.printStackTrace();
        }
    }

}